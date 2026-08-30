import Foundation

/// Line-oriented markdown tokenizer for the source pane (§5.1).
///
/// One line in, its spans out. It never looks at another line: everything
/// cross-line is carried by the state the caller passes in, which is what lets
/// §5.2 re-scan forward from an edit and stop as soon as the state matches
/// again. Every block-level predicate is `LineScanner`'s, so the pane cannot
/// draw a boundary the state machine does not honour.
public enum MarkdownTokenizer {
    /// Tokens for `line`, given the block state the line *begins* in and
    /// whether a paragraph is open above it — the second half of
    /// `LineScanner.ScanState` that a line-local pass cannot recover: a setext
    /// underline and an HTML block opener are both invisible without it.
    public static func tokens(
        for line: String, state: BlockState, paragraphOpen: Bool = false
    ) -> [SourceToken] {
        let units = Array(line.utf16)
        guard !units.isEmpty else { return [] }

        switch state {
        case .frontMatter:
            return [SourceToken(.frontMatter, 0, units.count)]
        case .indentedCode, .htmlBlock:
            return [SourceToken(.codeBody, 0, units.count)]
        case .fence(let marker, let length, _):
            // Only a fence of the *opening* marker and at least its length
            // closes the block; anything else inside is code, not a marker.
            return LineScanner.closesFence(line, marker: marker, length: length)
                ? [SourceToken(.fenceMarker, 0, units.count)]
                : [SourceToken(.codeBody, 0, units.count)]
        case .none:
            break
        }

        // An opening fence: marker plus its info string.
        if let fence = fenceOpening(line, units) { return fence }
        // An HTML block's opening line is part of the block, not prose above
        // it — the same treatment the lines beneath it get.
        if LineScanner.opensHTMLBlock(line, interruptingParagraph: paragraphOpen) {
            return [SourceToken(.codeBody, 0, units.count)]
        }
        // `===` or `---` under a paragraph is a heading's underline, not a
        // thematic break. The title above it is repainted by the highlighter,
        // which is the only place that can see two lines at once.
        if paragraphOpen, LineScanner.isSetextUnderline(line) {
            return [SourceToken(.headingMarker, 0, units.count)]
        }

        var tokens: [SourceToken] = []
        var cursor = indentWidth(units)

        // Block quotes nest, and each `>` is dimmed structure.
        while cursor < units.count, units[cursor] == ascii(">") {
            tokens.append(SourceToken(.quoteMarker, cursor, 1))
            cursor += 1
            if cursor < units.count, units[cursor] == ascii(" ") { cursor += 1 }
            cursor += indentWidth(units, from: cursor)
        }

        if let callout = calloutTag(units, from: cursor) {
            tokens.append(callout)
            cursor = callout.range.upperBound
        } else if let heading = headingMarker(units, from: cursor) {
            tokens.append(heading)
            cursor = heading.range.upperBound
            if cursor < units.count {
                tokens.append(SourceToken(.heading, cursor, units.count - cursor))
            }
            return tokens + inlineTokens(units, from: cursor)
        } else if let rule = thematicBreak(units, from: cursor) {
            return tokens + [rule]
        } else if let marker = listMarker(units, from: cursor) {
            tokens.append(marker)
            cursor = marker.range.upperBound
            if let box = taskBox(units, from: cursor) {
                tokens.append(box)
                cursor = box.range.upperBound
            }
        } else if let definition = footnoteDefinition(units, from: cursor) {
            tokens.append(definition)
            cursor = definition.range.upperBound
        }

        if isTableDelimiter(units) {
            return tokens + [SourceToken(.tableStructure, 0, units.count)]
        }

        tokens.append(contentsOf: inlineTokens(units, from: cursor))
        if let hard = hardBreak(units) { tokens.append(hard) }
        return tokens
    }

    /// The paragraph line above a setext underline, painted as the heading it
    /// turns out to be. Line-local tokenizing cannot know this when the title
    /// itself is scanned, so the highlighter repaints it one line later (§5.1).
    static func setextTitleTokens(for line: String) -> [SourceToken] {
        let units = Array(line.utf16)
        guard !units.isEmpty else { return [] }
        return [SourceToken(.heading, 0, units.count)] + inlineTokens(units, from: 0)
    }

    // MARK: - Block openers

    static func ascii(_ c: Unicode.Scalar) -> UInt16 { UInt16(c.value) }

    static func indentWidth(_ units: [UInt16], from start: Int = 0) -> Int {
        var i = start
        while i < units.count, units[i] == ascii(" ") || units[i] == ascii("\t") { i += 1 }
        return i - start
    }

    /// Delegated to `LineScanner.opensFence`, so a line the state machine does
    /// not treat as a fence — a backtick fence with a backtick in its info
    /// string, say — is never drawn as one.
    static func fenceOpening(_ line: String, _ units: [UInt16]) -> [SourceToken]? {
        guard case .fence(_, let length, let indent)? = LineScanner.opensFence(line)
        else { return nil }
        // Indent and marker are ASCII, so character and UTF-16 counts agree.
        let end = indent + length
        var tokens = [SourceToken(.fenceMarker, 0, end)]
        if end < units.count {
            tokens.append(SourceToken(.fenceInfo, end, units.count - end))
        }
        return tokens
    }

    static func headingMarker(_ units: [UInt16], from start: Int) -> SourceToken? {
        guard start < units.count, units[start] == ascii("#") else { return nil }
        var end = start
        while end < units.count, units[end] == ascii("#") { end += 1 }
        guard end - start <= 6 else { return nil }
        // A run of hashes is only a heading when a space follows, or it ends there.
        guard end == units.count || units[end] == ascii(" ") else { return nil }
        if end < units.count { end += 1 }
        return SourceToken(.headingMarker, start, end - start)
    }

    static func thematicBreak(_ units: [UInt16], from start: Int) -> SourceToken? {
        let body = units[start...].filter { $0 != ascii(" ") && $0 != ascii("\t") }
        guard body.count >= 3, let first = body.first,
              first == ascii("-") || first == ascii("*") || first == ascii("_"),
              body.allSatisfy({ $0 == first })
        else { return nil }
        return SourceToken(.listMarker, start, units.count - start)
    }

    static func listMarker(_ units: [UInt16], from start: Int) -> SourceToken? {
        guard start < units.count else { return nil }
        let c = units[start]
        if c == ascii("-") || c == ascii("*") || c == ascii("+") {
            guard start + 1 < units.count, units[start + 1] == ascii(" ") else { return nil }
            return SourceToken(.listMarker, start, 2)
        }
        var i = start
        while i < units.count, units[i] >= ascii("0"), units[i] <= ascii("9") { i += 1 }
        guard i > start, i < units.count,
              units[i] == ascii(".") || units[i] == ascii(")"),
              i + 1 < units.count, units[i + 1] == ascii(" ")
        else { return nil }
        return SourceToken(.listMarker, start, i - start + 2)
    }

    /// §5.1 asks for the checkbox *state* to be coloured, so the token carries
    /// it the way `.callout` carries its kind.
    static func taskBox(_ units: [UInt16], from start: Int) -> SourceToken? {
        guard start + 2 < units.count, units[start] == ascii("["),
              units[start + 2] == ascii("]")
        else { return nil }
        let inner = units[start + 1]
        guard inner == ascii(" ") || inner == ascii("x") || inner == ascii("X") else { return nil }
        return SourceToken(.taskBox(checked: inner != ascii(" ")), start, 3)
    }

    static func calloutTag(_ units: [UInt16], from start: Int) -> SourceToken? {
        guard start + 2 < units.count, units[start] == ascii("["),
              units[start + 1] == ascii("!"),
              let close = units[start...].firstIndex(of: ascii("]"))
        else { return nil }
        let name = String(decoding: units[(start + 2)..<close], as: UTF16.self).lowercased()
        guard let kind = CalloutKind(rawValue: name) else { return nil }
        var end = close + 1
        if end < units.count, units[end] == ascii("-") || units[end] == ascii("+") { end += 1 }
        return SourceToken(.callout(kind), start, end - start)
    }

    static func footnoteDefinition(_ units: [UInt16], from start: Int) -> SourceToken? {
        guard start + 1 < units.count, units[start] == ascii("["),
              units[start + 1] == ascii("^"),
              let close = units[start...].firstIndex(of: ascii("]")),
              close + 1 < units.count, units[close + 1] == ascii(":")
        else { return nil }
        return SourceToken(.footnote, start, close - start + 2)
    }

    static func isTableDelimiter(_ units: [UInt16]) -> Bool {
        var sawPipe = false
        var sawDash = false
        for unit in units {
            switch unit {
            case ascii("|"): sawPipe = true
            case ascii("-"): sawDash = true
            case ascii(":"), ascii(" "), ascii("\t"): continue
            default: return false
            }
        }
        return sawPipe && sawDash
    }

    /// Two or more trailing spaces are a hard break — invisible without a mark.
    static func hardBreak(_ units: [UInt16]) -> SourceToken? {
        var end = units.count
        while end > 0, units[end - 1] == ascii(" ") { end -= 1 }
        guard units.count - end >= 2, end > 0 else { return nil }
        return SourceToken(.hardBreak, end, units.count - end)
    }
}

// MARK: - Inline pass

extension MarkdownTokenizer {
    /// Past this many UTF-16 units a line gets block-level treatment only.
    /// The close searches below are linear in the line, and a line of several
    /// thousand unmatched delimiters is re-tokenized on every keystroke — the
    /// §12 budget is per keystroke, not per line.
    static let inlineScanLimit = 4_000

    /// One left-to-right pass over the line's body.
    ///
    /// Code spans and bracket pairs are resolved up front, in one linear pass
    /// each: nothing inside a code span may be mistaken for markup — the same
    /// guard the preprocessor applies in §3.1, for the same reason — and
    /// re-deriving a link's bracket nesting from every `[` is quadratic.
    static func inlineTokens(_ units: [UInt16], from start: Int) -> [SourceToken] {
        guard start < units.count, units.count <= inlineScanLimit else { return [] }
        var tokens: [SourceToken] = []
        let spans = codeSpans(units, from: start)
        let inCode = codeMask(spans, count: units.count)
        let pairs = bracketPairs(units, from: start)
        var nextSpan = 0
        var i = start

        // A close search that comes back empty proves no close exists after
        // its start, and the cursor only moves forward — so no search of the
        // same shape is ever run twice on one line (§12).
        var deadRuns: Set<Int> = []
        var deadDollars: Set<Int> = []
        var noWikiClose = false
        var noBracketClose = false

        func at(_ k: Int) -> UInt16? { (0..<units.count).contains(k) ? units[k] : nil }

        func runClose(_ marker: UInt16, count: Int, from: Int) -> Int? {
            let key = Int(marker) << 4 | count
            guard !deadRuns.contains(key) else { return nil }
            guard let close = closingRun(units, of: marker, count: count, from: from, inCode: inCode)
            else { deadRuns.insert(key); return nil }
            return close
        }

        func dollarClose(run: Int, from: Int) -> Int? {
            guard !deadDollars.contains(run) else { return nil }
            guard let close = closingDollar(units, from: from, run: run, inCode: inCode)
            else { deadDollars.insert(run); return nil }
            return close
        }

        while i < units.count {
            let c = units[i]

            // An escape hides whatever follows it.
            if c == ascii("\\"), i + 1 < units.count { i += 2; continue }

            // Code span, resolved in the pre-pass: an unpaired backtick run is
            // literal text and leaves no token behind (CommonMark), so typing
            // the first backtick of a pair no longer floods the line.
            while nextSpan < spans.count, spans[nextSpan].location < i { nextSpan += 1 }
            if nextSpan < spans.count, spans[nextSpan].location == i {
                tokens.append(SourceToken(.inlineCode, i, spans[nextSpan].length))
                i = NSMaxRange(spans[nextSpan])
                nextSpan += 1
                continue
            }

            // Wiki-link: [[Target]] or [[Target|Label]]
            if c == ascii("["), at(i + 1) == ascii("["), !noWikiClose {
                var j = i + 2
                while j + 1 < units.count,
                      !(units[j] == ascii("]") && units[j + 1] == ascii("]")) { j += 1 }
                if j + 1 < units.count {
                    tokens.append(SourceToken(.wikiMarker, i, 2))
                    tokens.append(SourceToken(.wikiLink, i + 2, j - i - 2))
                    tokens.append(SourceToken(.wikiMarker, j, 2))
                    i = j + 2
                    continue
                }
                noWikiClose = true
            }

            // Footnote reference: [^id]
            if c == ascii("["), at(i + 1) == ascii("^"), !noBracketClose {
                if let close = units[(i + 2)...].firstIndex(of: ascii("]")) {
                    tokens.append(SourceToken(.footnote, i, close - i + 1))
                    i = close + 1
                    continue
                }
                noBracketClose = true
            }

            // Link or image: [label](url), with the URL dimmed.
            if c == ascii("[") || (c == ascii("!") && at(i + 1) == ascii("[")) {
                let bracket = c == ascii("!") ? i + 1 : i
                if let labelEnd = pairs[bracket], at(labelEnd + 1) == ascii("("),
                   let urlEnd = pairs[labelEnd + 1] {
                    tokens.append(SourceToken(.linkMarker, i, bracket - i + 1))
                    tokens.append(SourceToken(.linkLabel, bracket + 1, labelEnd - bracket - 1))
                    tokens.append(SourceToken(.linkURL, labelEnd + 1, urlEnd - labelEnd))
                    i = urlEnd + 1
                    continue
                }
            }

            // Maths: $…$ inline, $$…$$ display. `$` opens only when not
            // followed by whitespace, so prices stay prose (§3.1).
            if c == ascii("$") {
                let open = at(i + 1) == ascii("$") ? 2 : 1
                if at(i + open).map({ $0 != ascii(" ") }) == true,
                   let closeStart = dollarClose(run: open, from: i + open) {
                    tokens.append(SourceToken(.mathDelimiter, i, open))
                    tokens.append(SourceToken(.math, i + open, closeStart - i - open))
                    tokens.append(SourceToken(.mathDelimiter, closeStart, open))
                    i = closeStart + open
                    continue
                }
            }

            // Emphasis runs: ***x***, **x**, *x*, _x_, ~~x~~
            if c == ascii("*") || c == ascii("_") || c == ascii("~") {
                var run = 0
                while i + run < units.count, units[i + run] == c { run += 1 }
                let wanted = c == ascii("~") ? 2 : min(run, 3)
                if run >= wanted, let closeStart = runClose(c, count: wanted, from: i + wanted) {
                    let kind: TokenKind = switch (c, wanted) {
                    case (ascii("~"), _): .strikethrough
                    case (_, 3): .strongEmphasis
                    case (_, 2): .strong
                    default: .emphasis
                    }
                    tokens.append(SourceToken(.emphasisMarker, i, wanted))
                    tokens.append(SourceToken(kind, i + wanted, closeStart - i - wanted))
                    tokens.append(SourceToken(.emphasisMarker, closeStart, wanted))
                    i = closeStart + wanted
                } else {
                    // The run is measured once and skipped whole: re-measuring
                    // it from each delimiter and rescanning forward from every
                    // one is quadratic in the length of the run (§12).
                    i += run
                }
                continue
            }

            if c == ascii("|") { tokens.append(SourceToken(.tableStructure, i, 1)) }
            i += 1
        }
        return tokens
    }

    /// The code spans in one line, in order. A backtick run with no matching
    /// run of the same length is literal text and opens nothing.
    static func codeSpans(_ units: [UInt16], from start: Int) -> [NSRange] {
        var spans: [NSRange] = []
        var dead: Set<Int> = []
        var i = start
        while i < units.count {
            if units[i] == ascii("\\") { i += 2; continue }
            guard units[i] == ascii("`") else { i += 1; continue }
            var run = 0
            while i + run < units.count, units[i + run] == ascii("`") { run += 1 }
            if !dead.contains(run), let end = closingBacktickRun(units, from: i + run, run: run) {
                spans.append(NSRange(location: i, length: end - i))
                i = end
            } else {
                dead.insert(run)
                i += run
            }
        }
        return spans
    }

    /// One flag per UTF-16 unit, or empty when the line holds no code span —
    /// which is the overwhelmingly common case, and costs nothing.
    static func codeMask(_ spans: [NSRange], count: Int) -> [Bool] {
        guard !spans.isEmpty else { return [] }
        var mask = [Bool](repeating: false, count: count)
        for span in spans {
            for index in span.location..<min(NSMaxRange(span), count) { mask[index] = true }
        }
        return mask
    }

    /// Every balanced `[…]` and `(…)` in the line, keyed by the opening index,
    /// resolved in one pass with a stack. Rescanning from each `[` instead is
    /// quadratic on a line of unbalanced brackets (§12).
    static func bracketPairs(_ units: [UInt16], from start: Int) -> [Int: Int] {
        var pairs: [Int: Int] = [:]
        var square: [Int] = []
        var round: [Int] = []
        var i = start
        while i < units.count {
            switch units[i] {
            case ascii("\\"): i += 1
            case ascii("["): square.append(i)
            case ascii("]"): if let open = square.popLast() { pairs[open] = i }
            case ascii("("): round.append(i)
            case ascii(")"): if let open = round.popLast() { pairs[open] = i }
            default: break
            }
            i += 1
        }
        return pairs
    }

    /// The index just past the run that closes a code span opened with `run`
    /// backticks, or nil when the line holds no such run.
    static func closingBacktickRun(_ units: [UInt16], from start: Int, run: Int) -> Int? {
        var i = start
        while i < units.count {
            guard units[i] == ascii("`") else { i += 1; continue }
            var close = 0
            while i + close < units.count, units[i + close] == ascii("`") { close += 1 }
            if close == run { return i + close }
            i += close
        }
        return nil
    }

    static func closingDollar(_ units: [UInt16], from start: Int, run: Int, inCode: [Bool]) -> Int? {
        var i = start
        while i < units.count {
            if !inCode.isEmpty, inCode[i] { i += 1; continue }
            if units[i] == ascii("\\") { i += 2; continue }
            if units[i] == ascii("$") {
                var length = 0
                while i + length < units.count, units[i + length] == ascii("$") { length += 1 }
                if length >= run, units[i - 1] != ascii(" ") { return i }
                i += length
                continue
            }
            i += 1
        }
        return nil
    }

    static func closingRun(
        _ units: [UInt16], of marker: UInt16, count: Int, from start: Int, inCode: [Bool]
    ) -> Int? {
        var i = start
        while i < units.count {
            if !inCode.isEmpty, inCode[i] { i += 1; continue }
            if units[i] == ascii("\\") { i += 2; continue }
            guard units[i] == marker else { i += 1; continue }
            var run = 0
            while i + run < units.count, units[i + run] == marker { run += 1 }
            if run >= count, i > start { return i }
            i += run
        }
        return nil
    }
}
