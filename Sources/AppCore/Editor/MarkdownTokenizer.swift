import Foundation

/// Line-oriented markdown tokenizer for the source pane (§5.1).
///
/// One line in, its spans out. It never looks at another line: everything
/// cross-line is carried by the `BlockState` the caller passes in, which is
/// what lets §5.2 re-scan forward from an edit and stop as soon as the state
/// matches again.
public enum MarkdownTokenizer {
    /// Tokens for `line`, given the block state the line *begins* in.
    public static func tokens(for line: String, state: BlockState) -> [SourceToken] {
        let units = Array(line.utf16)
        guard !units.isEmpty else { return [] }
        let whole = NSRange(location: 0, length: units.count)

        switch state {
        case .frontMatter:
            return [SourceToken(.frontMatter, 0, units.count)]
        case .indentedCode, .htmlBlock:
            return [SourceToken(.codeBody, 0, units.count)]
        case .fence:
            // A closing fence still reads as a fence marker, not as code.
            return isFenceLine(units)
                ? [SourceToken(.fenceMarker, 0, units.count)]
                : [SourceToken(.codeBody, 0, units.count)]
        case .none:
            break
        }
        _ = whole

        // An opening fence: marker plus its info string.
        if let fence = fenceOpening(units) { return fence }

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

    // MARK: - Block openers

    static func ascii(_ c: Unicode.Scalar) -> UInt16 { UInt16(c.value) }

    static func indentWidth(_ units: [UInt16], from start: Int = 0) -> Int {
        var i = start
        while i < units.count, units[i] == ascii(" ") || units[i] == ascii("\t") { i += 1 }
        return i - start
    }

    static func isFenceLine(_ units: [UInt16]) -> Bool {
        let indent = indentWidth(units)
        guard indent <= 3, indent < units.count else { return false }
        let marker = units[indent]
        guard marker == ascii("`") || marker == ascii("~") else { return false }
        var run = 0
        var i = indent
        while i < units.count, units[i] == marker { run += 1; i += 1 }
        return run >= 3
    }

    static func fenceOpening(_ units: [UInt16]) -> [SourceToken]? {
        guard isFenceLine(units) else { return nil }
        let indent = indentWidth(units)
        let marker = units[indent]
        var end = indent
        while end < units.count, units[end] == marker { end += 1 }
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

    static func taskBox(_ units: [UInt16], from start: Int) -> SourceToken? {
        guard start + 2 < units.count, units[start] == ascii("["),
              units[start + 2] == ascii("]")
        else { return nil }
        let inner = units[start + 1]
        guard inner == ascii(" ") || inner == ascii("x") || inner == ascii("X") else { return nil }
        return SourceToken(.taskBox, start, 3)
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
    /// One left-to-right pass over the line's body. Code spans are consumed
    /// whole, so nothing inside one is mistaken for markup — the same guard the
    /// preprocessor applies in §3.1, for the same reason.
    static func inlineTokens(_ units: [UInt16], from start: Int) -> [SourceToken] {
        var tokens: [SourceToken] = []
        var i = start

        func at(_ k: Int) -> UInt16? { (0..<units.count).contains(k) ? units[k] : nil }

        while i < units.count {
            let c = units[i]

            // An escape hides whatever follows it.
            if c == ascii("\\"), i + 1 < units.count { i += 2; continue }

            // Code span: find the matching backtick run.
            if c == ascii("`") {
                var run = 0
                while i + run < units.count, units[i + run] == ascii("`") { run += 1 }
                var j = i + run
                while j < units.count {
                    guard units[j] == ascii("`") else { j += 1; continue }
                    var close = 0
                    while j + close < units.count, units[j + close] == ascii("`") { close += 1 }
                    j += close
                    if close == run { break }
                }
                tokens.append(SourceToken(.inlineCode, i, min(j, units.count) - i))
                i = j
                continue
            }

            // Wiki-link: [[Target]] or [[Target|Label]]
            if c == ascii("["), at(i + 1) == ascii("[") {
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
            }

            // Footnote reference: [^id]
            if c == ascii("["), at(i + 1) == ascii("^"),
               let close = units[(i + 2)...].firstIndex(of: ascii("]")) {
                tokens.append(SourceToken(.footnote, i, close - i + 1))
                i = close + 1
                continue
            }

            // Link or image: [label](url), with the URL dimmed.
            if c == ascii("[") || (c == ascii("!") && at(i + 1) == ascii("[")) {
                let bracket = c == ascii("!") ? i + 1 : i
                if let labelEnd = matching(units, open: ascii("["), close: ascii("]"), from: bracket),
                   at(labelEnd + 1) == ascii("("),
                   let urlEnd = matching(units, open: ascii("("), close: ascii(")"), from: labelEnd + 1) {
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
                let display = at(i + 1) == ascii("$")
                let open = display ? 2 : 1
                if let closeStart = closingDollar(units, from: i + open, run: open) {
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
                if wanted >= (c == ascii("~") ? 2 : 1),
                   let closeStart = closingRun(units, of: c, count: wanted, from: i + wanted) {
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
                    continue
                }
            }

            if c == ascii("|") { tokens.append(SourceToken(.tableStructure, i, 1)) }
            i += 1
        }
        return tokens
    }

    static func matching(_ units: [UInt16], open: UInt16, close: UInt16, from start: Int) -> Int? {
        var depth = 0
        var i = start
        while i < units.count {
            if units[i] == ascii("\\") { i += 2; continue }
            if units[i] == open { depth += 1 }
            if units[i] == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    static func closingDollar(_ units: [UInt16], from start: Int, run: Int) -> Int? {
        guard start < units.count, units[start] != ascii(" ") else { return nil }
        var i = start
        while i < units.count {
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

    static func closingRun(_ units: [UInt16], of marker: UInt16, count: Int, from start: Int) -> Int? {
        var i = start
        while i < units.count {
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
