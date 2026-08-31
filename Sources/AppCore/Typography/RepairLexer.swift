import Foundation

/// One run of the document that shares a context.
public struct ContextSpan: Sendable, Equatable {
    public let range: Range<Int>          // UTF-16 offsets, the editor's units
    public let context: TypographyContext
}

/// §6.1's lexer: it recognises the construct the author *intended*, whichever
/// quote characters it currently carries.
///
/// The obvious implementation — walk the AST, apply prose rules to `Text`
/// nodes — fails on exactly the cases that motivate the feature. A link whose
/// title has been smart-quoted does not parse as a link; it parses as a
/// paragraph of literal text, so an AST classifier sees `[t](u “x”)` as prose,
/// concludes the curly quotes belong there, and leaves the damage. The errors
/// this tool exists to repair are precisely the ones that destroy the structure
/// a classifier would use to recognise them.
///
/// So the title delimiters below are matched as "a straight or curly quote of
/// either family", and the same for every other construct that can be damaged.
public enum RepairLexer {
    /// Both families, because a damaged construct is still the construct.
    static let doubleQuotes: Set<UInt16> = [0x22, 0x201C, 0x201D]
    static let singleQuotes: Set<UInt16> = [0x27, 0x2018, 0x2019]
    static var anyQuote: Set<UInt16> { doubleQuotes.union(singleQuotes) }

    public static func isQuote(_ unit: UInt16) -> Bool {
        doubleQuotes.contains(unit) || singleQuotes.contains(unit)
    }

    /// Contexts covering the whole document, in order, with no gaps.
    public static func spans(_ text: String) -> [ContextSpan] {
        var spans: [ContextSpan] = []
        var state = LineScanner.ScanState()
        let frontMatterEnd = LineScanner.frontMatterClose(splitLines(text).map(\.text))

        for (index, line) in splitLines(text).enumerated() {
            let inFrontMatter = frontMatterEnd.map { index + 1 <= $0 } ?? false
            let blockState = LineScanner.step(&state, line: line.text, insideFrontMatter: inFrontMatter)
            spans.append(contentsOf: classify(line, state: blockState, inFrontMatter: inFrontMatter))
        }
        return spans
    }

    /// Resolves each offset once. Later spans win, so callers can layer.
    public static func map(_ text: String) -> ContextMap {
        ContextMap(spans: spans(text), length: text.utf16.count)
    }

    // MARK: - Lines

    struct Line {
        let text: String
        let units: [UInt16]
        let start: Int                    // UTF-16 offset of the first character
    }

    /// Split on LF, CRLF and a lone CR, matching `LineScanner`, but in UTF-16
    /// offsets — the units `NSTextStorage` is addressed in.
    static func splitLines(_ text: String) -> [Line] {
        var lines: [Line] = []
        var current: [UInt16] = []
        var start = 0
        var index = 0
        let units = Array(text.utf16)
        while index < units.count {
            let unit = units[index]
            if unit == 0x0A || unit == 0x0D {
                lines.append(Line(text: String(decoding: current, as: UTF16.self),
                                  units: current, start: start))
                if unit == 0x0D, index + 1 < units.count, units[index + 1] == 0x0A { index += 1 }
                index += 1
                start = index
                current = []
                continue
            }
            current.append(unit)
            index += 1
        }
        lines.append(Line(text: String(decoding: current, as: UTF16.self),
                          units: current, start: start))
        return lines
    }

    // MARK: - One line

    /// One line's contexts, given the block state it *begins* in. §6.5's live
    /// marks ride §5.2's incremental pass, which already tracks that state —
    /// without it a mark inside a fence would be misclassified as prose.
    public static func spans(
        line text: String, state: BlockState, inFrontMatter: Bool, start: Int = 0
    ) -> [ContextSpan] {
        let units = Array(text.utf16)
        return classify(Line(text: text, units: units, start: start),
                        state: state, inFrontMatter: inFrontMatter)
    }

    private static func classify(
        _ line: Line, state: BlockState, inFrontMatter: Bool
    ) -> [ContextSpan] {
        let whole = line.start..<(line.start + line.units.count)
        guard !line.units.isEmpty else { return [] }

        // A front-matter fence is structural; the body between the fences is
        // front matter (§6.2 gives them different rules).
        if inFrontMatter {
            return [ContextSpan(range: whole,
                                context: isFence(line.units) ? .structural : .frontMatter)]
        }
        switch state {
        case .fence:
            // The opening and closing fence lines are structural; the body is
            // code. `LineScanner` reports the state a line *begins* in, so an
            // opening fence still reads `.none` and is handled below.
            return [ContextSpan(range: whole,
                                context: isFence(line.units) ? .structural : .code)]
        case .indentedCode:
            return [ContextSpan(range: whole, context: .code)]
        case .htmlBlock:
            return htmlSpans(line, from: 0)
        case .none, .frontMatter:
            break
        }

        // Whole-line structural forms. Getting these wrong is how a `---`
        // becomes an em dash and takes a thematic break or a table with it.
        if isFence(line.units) || isThematicBreak(line.units)
            || isSetextUnderline(line.units) || isTableDelimiter(line.units) {
            return [ContextSpan(range: whole, context: .structural)]
        }

        // A reference definition is a whole-line form with its own title rule.
        if let spans = referenceDefinition(line) { return spans }

        // Leading block markers — blockquote arrows, list bullets, heading
        // hashes — are structural; the remainder is content.
        var cursor = 0
        var spans: [ContextSpan] = []
        cursor = consumeBlockMarkers(line, into: &spans, from: cursor)
        spans.append(contentsOf: inlineSpans(line, from: cursor))
        return spans
    }

    /// Blockquote arrows, list markers and heading hashes, in that order.
    private static func consumeBlockMarkers(
        _ line: Line, into spans: inout [ContextSpan], from start: Int
    ) -> Int {
        var cursor = start
        var changed = true
        while changed {
            changed = false
            var probe = cursor
            while probe < line.units.count, line.units[probe] == 0x20 || line.units[probe] == 0x09 {
                probe += 1
            }
            guard probe < line.units.count else { break }
            let unit = line.units[probe]

            if unit == 0x3E {                                   // '>'
                var end = probe + 1
                if end < line.units.count, line.units[end] == 0x20 { end += 1 }
                spans.append(span(line, cursor..<end, .structural))
                cursor = end
                changed = true
                // A callout tag sits immediately after the arrow (§3.3).
                if let tag = calloutTag(line, from: cursor) {
                    spans.append(span(line, cursor..<tag, .address))
                    cursor = tag
                }
                continue
            }
            if unit == 0x23 {                                   // '#'
                var end = probe
                while end < line.units.count, line.units[end] == 0x23 { end += 1 }
                if end < line.units.count, line.units[end] == 0x20 || end == line.units.count {
                    spans.append(span(line, cursor..<end, .structural))
                    cursor = end
                    changed = true
                }
                continue
            }
            if let end = listMarker(line.units, from: probe) {
                spans.append(span(line, cursor..<end, .structural))
                cursor = end
                changed = true
                // A task box is machinery, not prose.
                if let box = taskBox(line.units, from: cursor) {
                    spans.append(span(line, cursor..<box, .structural))
                    cursor = box
                }
                continue
            }
        }
        return cursor
    }

    // MARK: - Inline constructs

    static func inlineSpans(_ line: Line, from start: Int) -> [ContextSpan] {
        var spans: [ContextSpan] = []
        var cursor = start
        var proseStart = start
        let units = line.units

        func closeProse(_ upTo: Int) {
            if upTo > proseStart { spans.append(span(line, proseStart..<upTo, .prose)) }
        }

        while cursor < units.count {
            let unit = units[cursor]

            // A backslash escape hides the next character from every rule.
            if unit == 0x5C, cursor + 1 < units.count {
                cursor += 2
                continue
            }
            if unit == 0x60, let end = codeSpan(units, from: cursor) {          // `
                closeProse(cursor)
                spans.append(span(line, cursor..<end, .code))
                cursor = end
                proseStart = cursor
                continue
            }
            if unit == 0x24, let math = mathSpan(units, from: cursor) {         // $
                closeProse(cursor)
                spans.append(span(line, cursor..<math, .maths))
                cursor = math
                proseStart = cursor
                continue
            }
            if unit == 0x3C {                                                   // <
                if let end = autolink(units, from: cursor) {
                    closeProse(cursor)
                    spans.append(span(line, cursor..<end, .address))
                    cursor = end
                    proseStart = cursor
                    continue
                }
                if let tag = htmlTag(line, from: cursor) {
                    closeProse(cursor)
                    spans.append(contentsOf: tag.spans)
                    cursor = tag.end
                    proseStart = cursor
                    continue
                }
            }
            if unit == 0x5B, cursor + 1 < units.count, units[cursor + 1] == 0x5B,
               let end = wikiLink(line, from: cursor) {                         // [[
                closeProse(cursor)
                spans.append(contentsOf: end.spans)
                cursor = end.end
                proseStart = cursor
                continue
            }
            if unit == 0x5B, let note = footnoteReference(units, from: cursor) { // [^
                closeProse(cursor)
                spans.append(span(line, cursor..<note, .address))
                cursor = note
                proseStart = cursor
                continue
            }
            // `[label](url "title")`, and the image form. The title delimiters
            // are matched in either quote family — that is the repair.
            if unit == 0x5B || (unit == 0x21 && cursor + 1 < units.count && units[cursor + 1] == 0x5B) {
                if let link = inlineLink(line, from: cursor) {
                    closeProse(cursor)
                    spans.append(contentsOf: link.spans)
                    cursor = link.end
                    proseStart = cursor
                    continue
                }
            }
            cursor += 1
        }
        closeProse(units.count)
        return spans
    }

    // MARK: - Construct recognisers

    static func codeSpan(_ units: [UInt16], from start: Int) -> Int? {
        var run = 0
        var index = start
        while index < units.count, units[index] == 0x60 { run += 1; index += 1 }
        var probe = index
        while probe < units.count {
            if units[probe] == 0x60 {
                var closing = 0
                var scan = probe
                while scan < units.count, units[scan] == 0x60 { closing += 1; scan += 1 }
                if closing == run { return scan }
                probe = scan
                continue
            }
            probe += 1
        }
        return nil
    }

    static func mathSpan(_ units: [UInt16], from start: Int) -> Int? {
        let display = start + 1 < units.count && units[start + 1] == 0x24
        let delimiter = display ? 2 : 1
        var probe = start + delimiter
        while probe < units.count {
            if units[probe] == 0x5C { probe += 2; continue }
            if units[probe] == 0x24 {
                if display {
                    if probe + 1 < units.count, units[probe + 1] == 0x24 { return probe + 2 }
                    probe += 1
                    continue
                }
                return probe + 1
            }
            probe += 1
        }
        return nil
    }

    static func autolink(_ units: [UInt16], from start: Int) -> Int? {
        var probe = start + 1
        var sawColon = false
        while probe < units.count {
            let unit = units[probe]
            if unit == 0x20 || unit == 0x09 { return nil }
            if unit == 0x3A || unit == 0x40 { sawColon = true }      // ':' or '@'
            if unit == 0x3E { return sawColon ? probe + 1 : nil }
            probe += 1
        }
        return nil
    }

    /// `<tag attr="value">`. The tag and its attribute names are machinery; the
    /// attribute *values* are §6.2's own context.
    static func htmlTag(_ line: Line, from start: Int) -> (spans: [ContextSpan], end: Int)? {
        let units = line.units
        var probe = start + 1
        if probe < units.count, units[probe] == 0x2F { probe += 1 }              // '/'
        guard probe < units.count, isLetter(units[probe]) else { return nil }
        var spans: [ContextSpan] = []
        var plainStart = start
        while probe < units.count {
            let unit = units[probe]
            if unit == 0x3E {                                                    // '>'
                spans.append(span(line, plainStart..<(probe + 1), .address))
                return (spans, probe + 1)
            }
            if isQuote(unit) {
                guard let close = matchingQuote(units, from: probe) else { return nil }
                // The delimiters stay machinery; only the value inside is the
                // attribute context, so a quote *is* replaceable at the edges.
                spans.append(span(line, plainStart..<probe, .address))
                spans.append(span(line, probe..<(close + 1), .htmlAttribute))
                plainStart = close + 1
                probe = close + 1
                continue
            }
            probe += 1
        }
        return nil
    }

    /// A quote of the same family, allowing for the curly forms a substitution
    /// may already have introduced.
    static func matchingQuote(_ units: [UInt16], from start: Int) -> Int? {
        let family: Set<UInt16> = doubleQuotes.contains(units[start]) ? doubleQuotes : singleQuotes
        var probe = start + 1
        while probe < units.count {
            if units[probe] == 0x5C { probe += 2; continue }
            if family.contains(units[probe]) { return probe }
            probe += 1
        }
        return nil
    }

    static func wikiLink(_ line: Line, from start: Int) -> (spans: [ContextSpan], end: Int)? {
        let units = line.units
        var probe = start + 2
        var pipe: Int?
        while probe + 1 < units.count {
            if units[probe] == 0x7C, pipe == nil { pipe = probe }                // '|'
            if units[probe] == 0x5D, units[probe + 1] == 0x5D {
                let end = probe + 2
                var spans: [ContextSpan] = []
                if let pipe {
                    spans.append(span(line, start..<pipe, .address))
                    // The label is what a reader reads.
                    spans.append(span(line, pipe..<(pipe + 1), .address))
                    spans.append(span(line, (pipe + 1)..<probe, .prose))
                    spans.append(span(line, probe..<end, .address))
                } else {
                    spans.append(span(line, start..<end, .address))
                }
                return (spans, end)
            }
            probe += 1
        }
        return nil
    }

    static func footnoteReference(_ units: [UInt16], from start: Int) -> Int? {
        guard start + 1 < units.count, units[start + 1] == 0x5E else { return nil }   // '^'
        var probe = start + 2
        while probe < units.count {
            if units[probe] == 0x5D { return probe + 1 }
            if units[probe] == 0x20 { return nil }
            probe += 1
        }
        return nil
    }

    static func calloutTag(_ line: Line, from start: Int) -> Int? {
        let units = line.units
        var probe = start
        while probe < units.count, units[probe] == 0x20 { probe += 1 }
        guard probe + 1 < units.count, units[probe] == 0x5B, units[probe + 1] == 0x21 else { return nil }
        while probe < units.count {
            if units[probe] == 0x5D {
                var end = probe + 1
                // `[!NOTE]-` and `[!NOTE]+` carry a fold marker.
                if end < units.count, units[end] == 0x2D || units[end] == 0x2B { end += 1 }
                return end
            }
            probe += 1
        }
        return nil
    }

    /// `[label](destination "title")` and `![alt](…)`.
    static func inlineLink(_ line: Line, from start: Int) -> (spans: [ContextSpan], end: Int)? {
        let units = line.units
        var probe = start
        if units[probe] == 0x21 { probe += 1 }
        guard probe < units.count, units[probe] == 0x5B else { return nil }
        let labelStart = probe
        var depth = 0
        while probe < units.count {
            if units[probe] == 0x5C { probe += 2; continue }
            if units[probe] == 0x5B { depth += 1 }
            if units[probe] == 0x5D {
                depth -= 1
                if depth == 0 { break }
            }
            probe += 1
        }
        guard probe < units.count, units[probe] == 0x5D else { return nil }
        let labelEnd = probe
        probe += 1
        guard probe < units.count, units[probe] == 0x28 else { return nil }       // '('
        let destinationStart = probe

        // Find the closing paren, skipping any inside a quoted title.
        var titleStart: Int?
        var titleEnd: Int?
        var scan = probe + 1
        while scan < units.count {
            if units[scan] == 0x5C { scan += 2; continue }
            if isQuote(units[scan]), titleStart == nil {
                guard let close = matchingQuote(units, from: scan) else { return nil }
                titleStart = scan
                titleEnd = close
                scan = close + 1
                continue
            }
            if units[scan] == 0x29 { break }                                      // ')'
            scan += 1
        }
        guard scan < units.count, units[scan] == 0x29 else { return nil }
        let end = scan + 1

        var spans: [ContextSpan] = []
        spans.append(span(line, start..<(labelStart + 1), .structural))
        // The label is prose; it is what the reader reads.
        spans.append(span(line, (labelStart + 1)..<labelEnd, .prose))
        if let titleStart, let titleEnd {
            spans.append(span(line, labelEnd..<titleStart, .address))
            spans.append(span(line, titleStart..<(titleEnd + 1), .linkTitle))
            spans.append(span(line, (titleEnd + 1)..<end, .address))
        } else {
            spans.append(span(line, labelEnd..<end, .address))
        }
        _ = destinationStart
        return (spans, end)
    }

    /// `[label]: destination "title"` — a whole-line form.
    static func referenceDefinition(_ line: Line) -> [ContextSpan]? {
        let units = line.units
        var probe = 0
        while probe < units.count, units[probe] == 0x20 { probe += 1 }
        guard probe < units.count, units[probe] == 0x5B else { return nil }
        let labelStart = probe
        while probe < units.count, units[probe] != 0x5D { probe += 1 }
        guard probe < units.count, probe + 1 < units.count, units[probe + 1] == 0x3A else { return nil }
        let afterColon = probe + 2

        // `[^a]: body` is a *footnote definition*, not a reference definition:
        // §6.2 puts footnote bodies squarely in prose, and its body carries
        // inline constructs of its own.
        if labelStart + 1 < units.count, units[labelStart + 1] == 0x5E {
            return [span(line, 0..<afterColon, .address)]
                + inlineSpans(line, from: afterColon)
        }

        var spans: [ContextSpan] = []
        spans.append(span(line, 0..<afterColon, .address))

        var scan = afterColon
        while scan < units.count, !isQuote(units[scan]) { scan += 1 }
        if scan < units.count, let close = matchingQuote(units, from: scan) {
            spans.append(span(line, afterColon..<scan, .address))
            spans.append(span(line, scan..<(close + 1), .referenceTitle))
            spans.append(span(line, (close + 1)..<units.count, .address))
        } else {
            spans.append(span(line, afterColon..<units.count, .address))
        }
        return spans
    }

    private static func htmlSpans(_ line: Line, from start: Int) -> [ContextSpan] {
        if let tag = htmlTag(line, from: start), tag.end >= line.units.count {
            return tag.spans
        }
        return [span(line, start..<line.units.count, .address)]
    }

    // MARK: - Whole-line shapes

    static func isFence(_ units: [UInt16]) -> Bool {
        var probe = 0
        while probe < units.count, units[probe] == 0x20 { probe += 1 }
        guard probe < units.count else { return false }
        let marker = units[probe]
        guard marker == 0x60 || marker == 0x7E || marker == 0x2D else { return false }
        var run = 0
        while probe < units.count, units[probe] == marker { run += 1; probe += 1 }
        // `---` opens front matter or closes it; three backticks or tildes open
        // a fence.
        return run >= 3
    }

    static func isThematicBreak(_ units: [UInt16]) -> Bool {
        var count = 0
        var marker: UInt16?
        for unit in units {
            if unit == 0x20 || unit == 0x09 { continue }
            if unit == 0x2D || unit == 0x2A || unit == 0x5F {
                if let marker, marker != unit { return false }
                marker = unit
                count += 1
                continue
            }
            return false
        }
        return count >= 3
    }

    static func isSetextUnderline(_ units: [UInt16]) -> Bool {
        var probe = 0
        while probe < units.count, units[probe] == 0x20 { probe += 1 }
        guard probe < units.count, units[probe] == 0x3D || units[probe] == 0x2D else { return false }
        let marker = units[probe]
        while probe < units.count, units[probe] == marker { probe += 1 }
        while probe < units.count, units[probe] == 0x20 { probe += 1 }
        return probe == units.count
    }

    static func isTableDelimiter(_ units: [UInt16]) -> Bool {
        var sawDash = false
        for unit in units {
            switch unit {
            case 0x2D: sawDash = true
            case 0x7C, 0x3A, 0x20, 0x09: continue
            default: return false
            }
        }
        return sawDash
    }

    static func listMarker(_ units: [UInt16], from start: Int) -> Int? {
        var probe = start
        let unit = units[probe]
        if unit == 0x2D || unit == 0x2A || unit == 0x2B {
            probe += 1
        } else if isDigit(unit) {
            while probe < units.count, isDigit(units[probe]) { probe += 1 }
            guard probe < units.count, units[probe] == 0x2E || units[probe] == 0x29 else { return nil }
            probe += 1
        } else {
            return nil
        }
        guard probe < units.count, units[probe] == 0x20 || units[probe] == 0x09 else { return nil }
        while probe < units.count, units[probe] == 0x20 || units[probe] == 0x09 { probe += 1 }
        return probe
    }

    static func taskBox(_ units: [UInt16], from start: Int) -> Int? {
        guard start + 2 < units.count, units[start] == 0x5B, units[start + 2] == 0x5D else { return nil }
        let inner = units[start + 1]
        guard inner == 0x20 || inner == 0x78 || inner == 0x58 else { return nil }
        var end = start + 3
        while end < units.count, units[end] == 0x20 { end += 1 }
        return end
    }

    static func isLetter(_ unit: UInt16) -> Bool {
        (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A)
    }
    static func isDigit(_ unit: UInt16) -> Bool { unit >= 0x30 && unit <= 0x39 }

    private static func span(_ line: Line, _ range: Range<Int>, _ context: TypographyContext) -> ContextSpan {
        ContextSpan(range: (line.start + range.lowerBound)..<(line.start + range.upperBound),
                    context: context)
    }
}

/// Offset to context, with the "exactly one" guarantee of §6.2 made explicit.
public struct ContextMap: Sendable {
    private let contexts: [UInt8]

    init(spans: [ContextSpan], length: Int) {
        var resolved = [UInt8](repeating: Self.index(of: .prose), count: max(0, length))
        for span in spans {
            let lower = max(0, span.range.lowerBound)
            let upper = min(length, span.range.upperBound)
            guard lower < upper else { continue }
            let value = Self.index(of: span.context)
            for offset in lower..<upper { resolved[offset] = value }
        }
        contexts = resolved
    }

    public var count: Int { contexts.count }

    public subscript(offset: Int) -> TypographyContext {
        guard offset >= 0, offset < contexts.count else { return .prose }
        return Self.all[Int(contexts[offset])]
    }

    static let all = TypographyContext.allCases
    static func index(of context: TypographyContext) -> UInt8 {
        UInt8(all.firstIndex(of: context) ?? 0)
    }
}
