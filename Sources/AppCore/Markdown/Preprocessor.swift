import Foundation

/// An inline construct lifted out of the source before parsing (§3.1).
///
/// Positions are `(line, byte columns within that line)` rather than global
/// byte offsets, because whole-line extraction blanks lines and shifts global
/// offsets. Columns within a surviving line are stable, since every inline
/// replacement preserves byte length.
public struct InlineSpan: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case mathInline, mathDisplay, footnoteReference, wikiLink
    }

    public let kind: Kind
    public let line: Int                 // 1-indexed
    public let columns: Range<Int>       // 0-indexed UTF-8 byte offsets within the line
    public let interior: Range<Int>      // the part replaced by filler; delimiters survive
    public let payload: String           // TeX, footnote id, or wiki target
    public let label: String?            // wiki-link display label, if given
}

/// Display maths spanning lines is a line-range extraction, not an inline one:
/// the interior lines are blanked, a single filler run stays on the opening
/// line, and the record carries the range (§3.1).
public struct DisplayMathBlock: Sendable, Equatable {
    public let startLine: Int            // 1-indexed
    public let endLine: Int
    public let tex: String
}

public struct FootnoteDefinition: Sendable, Equatable {
    public let id: String
    public let originLine: Int           // for rebasing sub-document ranges (§3.3)
    public let body: String
}

public struct PreprocessResult: Sendable {
    public let text: String                          // same line count; safe to parse
    public let frontMatter: [(key: String, value: String)]
    /// The line the closing `---` sits on, or 0 when there is no front matter.
    /// §7.1 interpolates over a block's *extent*, and the front-matter box is
    /// the one block whose source span is not derivable from the AST.
    public let frontMatterEnd: Int
    public let footnoteDefinitions: [FootnoteDefinition]
    public let inlineSpans: [InlineSpan]
    public let displayMath: [DisplayMathBlock]

    /// Lines that reach the parser blank, outside any fence or code block.
    /// swift-markdown exposes no looseness flag, so §3.3 derives list tightness
    /// from these (§3.3).
    public let blankLines: Set<Int>

    public var frontMatterValue: (String) -> String? {
        { key in frontMatter.first { $0.key.lowercased() == key.lowercased() }?.value }
    }
}

public enum Preprocessor {
    /// One byte, and passed through cmark verbatim. It must be one byte
    /// because cmark columns are UTF-8 byte offsets, and a multi-byte filler
    /// cannot pad a span of arbitrary byte length (§3.1).
    static let filler: UInt8 = 0x11

    public static func run(_ source: String) -> PreprocessResult {
        let lines = LineScanner.scan(source)
        var out = lines.map { Array($0.text.utf8) }

        // A literal U+0011 in the source is indistinguishable from our filler
        // and would take a recorded span's payload. One byte in, one byte out,
        // so every column survives (§3.1).
        for index in out.indices {
            for offset in out[index].indices where out[index][offset] == filler {
                out[index][offset] = 0x20
            }
        }

        let (frontMatter, frontMatterEnd) = extractFrontMatter(lines, into: &out)
        let footnotes = extractFootnoteDefinitions(lines, into: &out)
        var claimed: Set<Int> = []
        let displayMath = extractDisplayMath(lines, into: &out, claiming: &claimed)
        let spans = extractInlineSpans(lines, skipping: claimed, into: &out)

        let text = out.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
        var blankLines: Set<Int> = []
        for (index, bytes) in out.enumerated()
        where lines[index].state.isNone && bytes.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
            blankLines.insert(index + 1)
        }

        return PreprocessResult(
            text: text,
            frontMatter: frontMatter,
            frontMatterEnd: frontMatterEnd,
            footnoteDefinitions: footnotes,
            inlineSpans: spans,
            displayMath: displayMath,
            blankLines: blankLines
        )
    }

    // MARK: - Step 1: front matter

    static func extractFrontMatter(
        _ lines: [SourceLine], into out: inout [[UInt8]]
    ) -> (pairs: [(key: String, value: String)], close: Int) {
        // Validated by the same rule the lexer used, so the two never disagree
        // about whether a leading `---` opened front matter or a thematic break.
        guard let close = LineScanner.frontMatterClose(lines.map(\.text)) else { return ([], 0) }

        var pairs: [(key: String, value: String)] = []
        for line in lines where line.number > 1 && line.number < close {
            if let colon = line.text.firstIndex(of: ":") {
                let key = String(line.text[..<colon]).trimmingCharacters(in: .whitespaces)
                var value = String(line.text[line.text.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
                if value.count >= 2, let f = value.first, let l = value.last,
                   f == l, f == "\"" || f == "'" {
                    value = String(value.dropFirst().dropLast())
                }
                if !key.isEmpty { pairs.append((key, value)) }
            }
        }
        // Blank the whole block, fences included — line count is preserved, so
        // every SourceRange still indexes the real file.
        for number in 1...close { out[number - 1] = [] }
        return (pairs, close)
    }

    // MARK: - Step 2: footnote definitions

    static func extractFootnoteDefinitions(
        _ lines: [SourceLine], into out: inout [[UInt8]]
    ) -> [FootnoteDefinition] {
        var definitions: [FootnoteDefinition] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard line.state.isNone, !out[line.number - 1].isEmpty,
                  let match = matchFootnoteDefinition(line.text)
            else { index += 1; continue }

            var body = [match.body]
            out[line.number - 1] = []
            var next = index + 1
            while next < lines.count {
                let candidate = lines[next]
                let text = candidate.text
                let isContinuation = text.hasPrefix("    ") || text.hasPrefix("\t")
                let isBlank = text.trimmingCharacters(in: .whitespaces).isEmpty
                guard isContinuation || isBlank else { break }
                if isBlank, next + 1 < lines.count,
                   !(lines[next + 1].text.hasPrefix("    ") || lines[next + 1].text.hasPrefix("\t")) {
                    break
                }
                body.append(isBlank ? "" : String(text.drop { $0 == " " || $0 == "\t" }))
                out[candidate.number - 1] = []
                next += 1
            }
            definitions.append(
                FootnoteDefinition(
                    id: match.id,
                    originLine: line.number,
                    body: body.joined(separator: "\n")
                )
            )
            index = next
        }
        return definitions
    }

    static func matchFootnoteDefinition(_ line: String) -> (id: String, body: String)? {
        guard line.hasPrefix("[^") else { return nil }
        let afterMarker = line.dropFirst(2)
        guard let closeBracket = afterMarker.firstIndex(of: "]") else { return nil }
        let id = String(afterMarker[..<closeBracket])
        guard !id.isEmpty else { return nil }
        let rest = afterMarker[afterMarker.index(after: closeBracket)...]
        guard rest.first == ":" else { return nil }
        return (id, String(rest.dropFirst()).trimmingCharacters(in: .whitespaces))
    }

    // MARK: - Step 3: display maths spanning lines

    /// Blanks the interior and the closing fence, leaving the opening `$$` and
    /// one filler run behind so the block still occupies a paragraph at its own
    /// line — which is what §3.3 matches the record against.
    static func extractDisplayMath(
        _ lines: [SourceLine], into out: inout [[UInt8]], claiming claimed: inout Set<Int>
    ) -> [DisplayMathBlock] {
        var blocks: [DisplayMathBlock] = []
        var index = 0
        var atBlockStart = true

        while index < lines.count {
            let line = lines[index]
            let bytes = out[line.number - 1]
            let blank = bytes.allSatisfy { $0 == 0x20 || $0 == 0x09 }

            guard line.state.isNone, !blank, atBlockStart,
                  let openEnd = displayMathOpening(bytes)
            else {
                atBlockStart = blank || !line.state.isNone
                index += 1
                continue
            }

            // Scan for the closing fence, stopping at the first line that has
            // left the `none` state rather than running to the end of the file.
            var close: Int?
            var scan = index + 1
            while scan < lines.count, lines[scan].state.isNone {
                let text = String(decoding: out[lines[scan].number - 1], as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                if text.hasSuffix("$$") { close = scan; break }
                scan += 1
            }
            guard let close else {
                atBlockStart = false
                index += 1
                continue
            }

            var tex = [String(decoding: bytes[openEnd...], as: UTF8.self)]
            for between in (index + 1)..<close {
                tex.append(String(decoding: out[lines[between].number - 1], as: UTF8.self))
                out[lines[between].number - 1] = []
                claimed.insert(lines[between].number)
            }
            let closing = String(decoding: out[lines[close].number - 1], as: UTF8.self)
            tex.append(String(closing.trimmingCharacters(in: .whitespaces).dropLast(2)))
            out[lines[close].number - 1] = []
            claimed.insert(lines[close].number)

            for offset in openEnd..<out[line.number - 1].count {
                out[line.number - 1][offset] = filler
            }
            claimed.insert(line.number)

            blocks.append(
                DisplayMathBlock(
                    startLine: line.number,
                    endLine: lines[close].number,
                    tex: tex.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                )
            )
            index = close + 1
            atBlockStart = true
        }
        return blocks
    }

    /// The byte offset just past a line-opening `$$`, when the rest of the line
    /// holds no second `$$` — that case is the one-line span of `scanLine`.
    static func displayMathOpening(_ bytes: [UInt8]) -> Int? {
        var start = 0
        while start < bytes.count, bytes[start] == 0x20 || bytes[start] == 0x09 { start += 1 }
        guard start + 1 < bytes.count, bytes[start] == dollar, bytes[start + 1] == dollar
        else { return nil }
        var index = start + 2
        while index + 1 < bytes.count {
            if bytes[index] == dollar, bytes[index + 1] == dollar { return nil }
            index += 1
        }
        return start + 2
    }

    // MARK: - Step 4: inline constructs

    static func extractInlineSpans(
        _ lines: [SourceLine], skipping claimed: Set<Int>, into out: inout [[UInt8]]
    ) -> [InlineSpan] {
        let tableRows = tableRowLines(lines, out)
        var spans: [InlineSpan] = []
        var index = 0
        var atBlockStart = true

        while index < lines.count {
            let line = lines[index]
            var bytes = out[line.number - 1]
            let blank = bytes.allSatisfy { $0 == 0x20 || $0 == 0x09 }

            guard line.state.isNone, !blank, !claimed.contains(line.number) else {
                atBlockStart = blank || !line.state.isNone
                index += 1
                continue
            }

            // A link reference definition never reaches inline parsing: cmark
            // consumes it whole, so a placeholder written into one corrupts the
            // destination and strands the span (§3.1's skip list).
            if atBlockStart, let consumed = referenceDefinitionLines(lines, out, at: index) {
                index += consumed
                atBlockStart = true
                continue
            }

            var found = scanLine(bytes, line: line.number)
            if tableRows.contains(line.number) {
                // Filling a `|` moves the row's cell boundaries, and every range
                // downstream is measured against the original (§3.1).
                found = found.filter { !containsUnescapedPipe(bytes, $0.columns) }
            }
            for span in found {
                // Keep the literal delimiter bytes and fill only the interior:
                // cmark decides emphasis from the punctuation class of the
                // characters flanking a delimiter run, so letter-like filler at
                // the edge would silently destroy adjacent emphasis (§3.1).
                for i in span.interior where i >= 0 && i < bytes.count { bytes[i] = filler }
            }
            out[line.number - 1] = bytes
            spans.append(contentsOf: found)

            atBlockStart = false
            index += 1
        }
        return spans
    }

    /// `^ {0,3}[label]: destination "title"`, with the destination and title
    /// allowed to fall onto following lines. Returns the number of lines the
    /// definition occupies.
    static func referenceDefinitionLines(
        _ lines: [SourceLine], _ out: [[UInt8]], at index: Int
    ) -> Int? {
        func text(_ offset: Int) -> String {
            String(decoding: out[lines[offset].number - 1], as: UTF8.self)
        }
        let line = text(index)
        guard LineScanner.indentWidth(line) <= 3 else { return nil }
        var rest = line.drop { $0 == " " || $0 == "\t" }
        guard rest.first == "[" else { return nil }
        rest = rest.dropFirst()

        var label = ""
        var closed = false
        while let character = rest.first {
            rest = rest.dropFirst()
            if character == "\\" { rest = rest.dropFirst(); continue }
            if character == "]" { closed = true; break }
            if character == "[" { return nil }
            label.append(character)
        }
        guard closed, !label.trimmingCharacters(in: .whitespaces).isEmpty, rest.first == ":"
        else { return nil }

        var consumed = 1
        var destination = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        if destination.isEmpty {
            guard index + 1 < lines.count, lines[index + 1].state.isNone,
                  !LineScanner.isBlank(text(index + 1))
            else { return nil }
            destination = text(index + 1).trimmingCharacters(in: .whitespaces)
            consumed += 1
        }
        // An optional title may sit on its own line beneath the destination.
        if !destination.contains(" "), index + consumed < lines.count,
           lines[index + consumed].state.isNone {
            let title = text(index + consumed).trimmingCharacters(in: .whitespaces)
            if title.count >= 2, let first = title.first,
               first == "\"" || first == "'" || first == "(" {
                consumed += 1
            }
        }
        return consumed
    }

    /// The lines cmark will read as table rows: a delimiter row, the header
    /// above it, and the body rows beneath.
    static func tableRowLines(_ lines: [SourceLine], _ out: [[UInt8]]) -> Set<Int> {
        func text(_ offset: Int) -> String {
            String(decoding: out[lines[offset].number - 1], as: UTF8.self)
        }
        var rows: Set<Int> = []
        guard lines.count > 1 else { return rows }
        for index in 1..<lines.count {
            guard lines[index].state.isNone, lines[index - 1].state.isNone else { continue }
            let delimiter = text(index).trimmingCharacters(in: .whitespaces)
            guard delimiter.contains("|"), delimiter.contains("-"),
                  delimiter.allSatisfy({ $0 == "|" || $0 == "-" || $0 == ":" || $0 == " " })
            else { continue }
            let header = text(index - 1)
            guard !LineScanner.isBlank(header), header.contains("|") else { continue }

            rows.insert(lines[index - 1].number)
            rows.insert(lines[index].number)
            var body = index + 1
            while body < lines.count, lines[body].state.isNone, !LineScanner.isBlank(text(body)) {
                rows.insert(lines[body].number)
                body += 1
            }
        }
        return rows
    }

    static func containsUnescapedPipe(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        var index = range.lowerBound
        while index < min(range.upperBound, bytes.count) {
            if bytes[index] == backslash { index += 2; continue }
            if bytes[index] == pipe { return true }
            index += 1
        }
        return false
    }
}

private let backtick = UInt8(ascii: "`")
private let backslash = UInt8(ascii: "\\")
private let dollar = UInt8(ascii: "$")
private let openBracket = UInt8(ascii: "[")
private let closeBracket = UInt8(ascii: "]")
private let openParen = UInt8(ascii: "(")
private let closeParen = UInt8(ascii: ")")
private let caret = UInt8(ascii: "^")
private let lessThan = UInt8(ascii: "<")
private let greaterThan = UInt8(ascii: ">")
private let pipe = UInt8(ascii: "|")

extension Preprocessor {
    /// One left-to-right pass. Code spans, autolinks, inline HTML and link
    /// destinations are skipped wholesale, so nothing inside them is ever
    /// mistaken for a construct (§3.1) — without the destination skip,
    /// `[a](http://x/$y$/z)` would take a placeholder inside its URL.
    ///
    /// Every unmatched delimiter records that its closer is absent from the
    /// rest of the line and stops looking. Resuming the outer scan at `i + 1`
    /// after a failed search is quadratic: measured, a single line of 64 KB of
    /// `[[` took 1.4 s against §12's sub-second budget for a whole megabyte.
    static func scanLine(_ bytes: [UInt8], line: Int) -> [InlineSpan] {
        var spans: [InlineSpan] = []
        let n = bytes.count
        var i = 0
        var noAngleClose = false
        var noWikiClose = false
        var noCloseBracket = false
        var noDisplayClose = false
        var noInlineClose = false
        var noEscapeClose: Set<UInt8> = []

        func at(_ k: Int) -> UInt8? { (0..<n).contains(k) ? bytes[k] : nil }
        func isBlank(_ b: UInt8?) -> Bool { b == nil || b == 0x20 || b == 0x09 }
        func isDigit(_ b: UInt8?) -> Bool { b.map { $0 >= 0x30 && $0 <= 0x39 } ?? false }
        func slice(_ r: Range<Int>) -> String { String(decoding: bytes[r], as: UTF8.self) }

        func add(_ kind: InlineSpan.Kind, _ span: Range<Int>, open: Int, close: Int,
                 payload: String, label: String? = nil) {
            spans.append(
                InlineSpan(
                    kind: kind, line: line, columns: span,
                    interior: (span.lowerBound + open)..<(span.upperBound - close),
                    payload: payload, label: label
                )
            )
        }

        while i < n {
            let b = bytes[i]

            // An escaped character is literal: `\$` is not maths (§3.1).
            if b == backslash, i + 1 < n {
                let next = bytes[i + 1]
                if next == openParen || next == openBracket, !noEscapeClose.contains(next) {
                    let closer: UInt8 = next == openParen ? closeParen : closeBracket
                    if let end = closingEscape(bytes, from: i + 2, closer: closer) {
                        let span = i..<(end + 2)
                        add(next == openParen ? .mathInline : .mathDisplay, span,
                            open: 2, close: 2, payload: slice((i + 2)..<end))
                        i = end + 2
                        continue
                    }
                    noEscapeClose.insert(next)
                }
                i += 2
                continue
            }

            // Code span: skip to the matching backtick run.
            if b == backtick {
                var run = 0
                while i + run < n, bytes[i + run] == backtick { run += 1 }
                var j = i + run
                while j < n {
                    guard bytes[j] == backtick else { j += 1; continue }
                    var close = 0
                    while j + close < n, bytes[j + close] == backtick { close += 1 }
                    j += close
                    if close == run { break }
                }
                i = j
                continue
            }

            // Autolink or inline HTML tag.
            if b == lessThan, !noAngleClose {
                if let close = bytes[i..<n].firstIndex(of: greaterThan) {
                    i = close + 1
                    continue
                }
                noAngleClose = true
            }

            // Link or image destination.
            if b == closeBracket, at(i + 1) == openParen {
                var depth = 1
                var j = i + 2
                while j < n, depth > 0 {
                    if bytes[j] == backslash { j += 2; continue }
                    if bytes[j] == openParen { depth += 1 }
                    if bytes[j] == closeParen { depth -= 1 }
                    j += 1
                }
                i = j
                continue
            }

            // Wiki-link: [[Target]] or [[Target|Label]]
            if b == openBracket, at(i + 1) == openBracket, !noWikiClose {
                var j = i + 2
                while j + 1 < n, !(bytes[j] == closeBracket && bytes[j + 1] == closeBracket) { j += 1 }
                if j + 1 < n {
                    let inner = slice((i + 2)..<j)
                    let parts = inner.split(separator: "|", maxSplits: 1).map(String.init)
                    add(.wikiLink, i..<(j + 2), open: 2, close: 2,
                        payload: parts.first ?? "", label: parts.count > 1 ? parts[1] : nil)
                    i = j + 2
                    continue
                }
                noWikiClose = true
            }

            // Footnote reference: [^id]
            if b == openBracket, at(i + 1) == caret, !noCloseBracket {
                if let close = bytes[(i + 2)..<n].firstIndex(of: closeBracket) {
                    let id = slice((i + 2)..<close)
                    if !id.isEmpty, !id.contains(" ") {
                        add(.footnoteReference, i..<(close + 1), open: 2, close: 1, payload: id)
                        i = close + 1
                        continue
                    }
                } else {
                    noCloseBracket = true
                }
            }

            // Display maths: $$ … $$ on one line.
            if b == dollar, at(i + 1) == dollar, !noDisplayClose {
                var j = i + 2
                while j + 1 < n, !(bytes[j] == dollar && bytes[j + 1] == dollar) { j += 1 }
                if j + 1 < n {
                    add(.mathDisplay, i..<(j + 2), open: 2, close: 2, payload: slice((i + 2)..<j))
                    i = j + 2
                    continue
                }
                noDisplayClose = true
            }

            // Inline maths: opens only when not followed by whitespace and
            // closes on a `$` not preceded by whitespace, so `costs $5 and $10`
            // stays prose (§3.1).
            if b == dollar, !isBlank(at(i + 1)), !noInlineClose {
                var j = i + 1
                var escaped = false
                while j < n {
                    if bytes[j] == backslash { escaped = true; j += 2; continue }
                    // A `$` glued to a digit is the next price, not a closing
                    // delimiter: `$5-$10` and `US$5 and CA$10` are prose.
                    if bytes[j] == dollar, !isBlank(at(j - 1)), !isDigit(at(j + 1)) { break }
                    j += 1
                }
                if j < n, bytes[j] == dollar, j > i + 1 {
                    let payload = slice((i + 1)..<j)
                    if looksLikeMaths(payload) {
                        add(.mathInline, i..<(j + 1), open: 1, close: 1, payload: payload)
                        i = j + 1
                        continue
                    }
                } else if !escaped {
                    // The closing test reads only the candidate and its
                    // neighbours, so a closer absent from here to the end of the
                    // line is absent from every later start too.
                    noInlineClose = true
                }
            }

            i += 1
        }
        return spans
    }

    /// Rejects the shapes money takes. A candidate holding a second unescaped
    /// `$` spans two prices (`US$5 and CA$10`); one that starts with a digit and
    /// holds nothing TeX-ish is a range (`$5-$10`, `$1,000-$2,000`).
    static func looksLikeMaths(_ payload: String) -> Bool {
        var escaped = false
        for character in payload {
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if character == "$" { return false }
        }
        guard let first = payload.first, first.isASCII, first.isNumber else { return true }
        return payload.contains { $0.isLetter || "\\^_{}=+*/<>~%&".contains($0) }
    }

    private static func closingEscape(_ bytes: [UInt8], from start: Int, closer: UInt8) -> Int? {
        var j = start
        while j + 1 < bytes.count {
            if bytes[j] == backslash, bytes[j + 1] == closer { return j }
            j += 1
        }
        return nil
    }
}
