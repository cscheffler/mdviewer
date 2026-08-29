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

public struct FootnoteDefinition: Sendable, Equatable {
    public let id: String
    public let originLine: Int           // for rebasing sub-document ranges (§3.3)
    public let body: String
}

public struct PreprocessResult: Sendable {
    public let text: String                          // same line count; safe to parse
    public let frontMatter: [(key: String, value: String)]
    public let footnoteDefinitions: [FootnoteDefinition]
    public let inlineSpans: [InlineSpan]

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

        let frontMatter = extractFrontMatter(lines, into: &out)
        let footnotes = extractFootnoteDefinitions(lines, into: &out)
        let spans = extractInlineSpans(lines, into: &out)

        let text = out.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
        return PreprocessResult(
            text: text,
            frontMatter: frontMatter,
            footnoteDefinitions: footnotes,
            inlineSpans: spans
        )
    }

    // MARK: - Step 1: front matter

    static func extractFrontMatter(
        _ lines: [SourceLine], into out: inout [[UInt8]]
    ) -> [(key: String, value: String)] {
        guard let first = lines.first, first.text == "---" else { return [] }
        guard let close = lines.dropFirst().first(where: { $0.text == "---" || $0.text == "..." })
        else { return [] }

        var pairs: [(key: String, value: String)] = []
        for line in lines where line.number > 1 && line.number < close.number {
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
        for number in first.number...close.number { out[number - 1] = [] }
        return pairs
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

    // MARK: - Step 3: inline constructs

    static func extractInlineSpans(
        _ lines: [SourceLine], into out: inout [[UInt8]]
    ) -> [InlineSpan] {
        var spans: [InlineSpan] = []
        for line in lines {
            guard line.state.isNone, !out[line.number - 1].isEmpty else { continue }
            var bytes = out[line.number - 1]
            let found = scanLine(bytes, line: line.number)
            for span in found {
                // Keep the literal delimiter bytes and fill only the interior:
                // cmark decides emphasis from the punctuation class of the
                // characters flanking a delimiter run, so letter-like filler at
                // the edge would silently destroy adjacent emphasis (§3.1).
                for i in span.interior where i >= 0 && i < bytes.count { bytes[i] = filler }
            }
            out[line.number - 1] = bytes
            spans.append(contentsOf: found)
        }
        return spans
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

extension Preprocessor {
    /// One left-to-right pass. Code spans, autolinks, inline HTML and link
    /// destinations are skipped wholesale, so nothing inside them is ever
    /// mistaken for a construct (§3.1) — without the destination skip,
    /// `[a](http://x/$y$/z)` would take a placeholder inside its URL.
    static func scanLine(_ bytes: [UInt8], line: Int) -> [InlineSpan] {
        var spans: [InlineSpan] = []
        let n = bytes.count
        var i = 0

        func at(_ k: Int) -> UInt8? { (0..<n).contains(k) ? bytes[k] : nil }
        func isBlank(_ b: UInt8?) -> Bool { b == nil || b == 0x20 || b == 0x09 }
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
                if next == openParen || next == openBracket {
                    let closer: UInt8 = next == openParen ? closeParen : closeBracket
                    if let end = closingEscape(bytes, from: i + 2, closer: closer) {
                        let span = i..<(end + 2)
                        add(next == openParen ? .mathInline : .mathDisplay, span,
                            open: 2, close: 2, payload: slice((i + 2)..<end))
                        i = end + 2
                        continue
                    }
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
            if b == lessThan, let close = bytes[i..<n].firstIndex(of: greaterThan) {
                i = close + 1
                continue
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
            if b == openBracket, at(i + 1) == openBracket {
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
            }

            // Footnote reference: [^id]
            if b == openBracket, at(i + 1) == caret,
               let close = bytes[(i + 2)..<n].firstIndex(of: closeBracket) {
                let id = slice((i + 2)..<close)
                if !id.isEmpty, !id.contains(" ") {
                    add(.footnoteReference, i..<(close + 1), open: 2, close: 1, payload: id)
                    i = close + 1
                    continue
                }
            }

            // Display maths: $$ … $$ on one line.
            if b == dollar, at(i + 1) == dollar {
                var j = i + 2
                while j + 1 < n, !(bytes[j] == dollar && bytes[j + 1] == dollar) { j += 1 }
                if j + 1 < n {
                    add(.mathDisplay, i..<(j + 2), open: 2, close: 2, payload: slice((i + 2)..<j))
                    i = j + 2
                    continue
                }
            }

            // Inline maths: opens only when not followed by whitespace and
            // closes on a `$` not preceded by whitespace, so `costs $5 and $10`
            // stays prose (§3.1).
            if b == dollar, !isBlank(at(i + 1)) {
                var j = i + 1
                while j < n {
                    if bytes[j] == backslash { j += 2; continue }
                    if bytes[j] == dollar, !isBlank(at(j - 1)) { break }
                    j += 1
                }
                if j < n, bytes[j] == dollar, j > i + 1 {
                    add(.mathInline, i..<(j + 1), open: 1, close: 1, payload: slice((i + 1)..<j))
                    i = j + 1
                    continue
                }
            }

            i += 1
        }
        return spans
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
