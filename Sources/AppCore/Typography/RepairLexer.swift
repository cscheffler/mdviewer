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
        let lines = splitLines(text)
        var spans: [ContextSpan] = []
        var state = ContainerState()
        let frontMatterEnd = LineScanner.frontMatterClose(lines.map(\.text))

        for (index, line) in lines.enumerated() {
            let inFrontMatter = frontMatterEnd.map { index + 1 <= $0 } ?? false
            let peeled = peel(line, state: &state, inFrontMatter: inFrontMatter)
            spans.append(contentsOf: classify(line, peeled: peeled))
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

    // MARK: - Containers (§6.2)

    /// One open container: a blockquote, or a list item whose content sits
    /// `indent` columns past its own container's content column.
    enum Container: Equatable, Sendable {
        case quote
        case listItem(indent: Int)
    }

    /// The container stack a line begins in, with a scanner state per level.
    ///
    /// The lexer used to classify a line once, from its raw text: `spans`
    /// computed the block state from the unstripped line, `classify` ran the
    /// whole-line predicates on the unstripped line, and the prefixes were
    /// stripped only after both decisions were final. Two document-corrupting
    /// bugs came straight out of that, both verified on HEAD 7b79214:
    /// `* ---` / `+ ---` / `1. ---` became `* —` and destroyed the rule, and
    /// `> ``` ` never opened a fence, so `> let a = b -- c` was rewritten under
    /// the *prose* rule — which means setting `codeDash` to `.off` gave no
    /// protection at all.
    ///
    /// So prefixes are peeled first, and each level carries its own
    /// `LineScanner.ScanState`: a fence opened inside a blockquote closes
    /// inside it, and the root's state survives the blockquote either way.
    public struct ContainerState: Equatable, Sendable {
        var containers: [Container] = []
        /// `scans[d]` is the state of the content at depth `d`. `scans[0]` is
        /// the document root, so there is always at least one.
        var scans: [LineScanner.ScanState] = [LineScanner.ScanState()]

        public init() {}

        /// Seeds the root from a caller that tracks the block state itself —
        /// §5.2's incremental pass, which carries one per line.
        init(root: BlockState, paragraphOpen: Bool) {
            scans[0].block = root
            scans[0].paragraphOpen = paragraphOpen
        }
    }

    /// One line with its container prefixes removed.
    struct Peeled {
        /// Line-relative, and all structural: `>` arrows and list markers.
        var prefixes: [Range<Int>] = []
        var contentStart = 0
        /// The block state the *content* begins in.
        var state: BlockState = .none
        /// Whether a paragraph was open at the content's own level, which is
        /// what decides whether a `[x]:` line can be a reference definition.
        var paragraphOpen = false
        var consumedQuote = false
        var openedList = false
    }

    /// A leaf block swallows its lines whole, so no container marker inside one
    /// is a marker at all — `> a` inside a fenced block is code, not a quote.
    static func isLeafBlock(_ state: BlockState) -> Bool {
        switch state {
        case .fence, .indentedCode, .htmlBlock: true
        case .none, .frontMatter: false
        }
    }

    /// Peels this line's container prefixes, advances the scanner at every open
    /// level, and reports the block state the content begins in.
    static func peel(
        _ line: Line, state: inout ContainerState, inFrontMatter: Bool
    ) -> Peeled {
        if inFrontMatter {
            // Front matter is decided for the whole block (§3.1); nothing can
            // be open across it.
            state = ContainerState()
            _ = LineScanner.step(&state.scans[0], line: line.text, insideFrontMatter: true)
            return Peeled(state: .frontMatter)
        }

        let units = line.units
        var peeled = Peeled()
        var cursor = 0
        var column = 0
        var depth = 0
        var levelStart = [0]
        var levelColumn = [0]
        let blank = isBlank(units, from: 0)

        // 1. Continue the containers already open, outermost first.
        matching: while depth < state.containers.count, !isLeafBlock(state.scans[depth].block) {
            switch state.containers[depth] {
            case .quote:
                guard let marker = quoteMarker(units, from: cursor, column: column) else {
                    break matching
                }
                peeled.prefixes.append(cursor..<marker.index)
                cursor = marker.index
                column = marker.column
                peeled.consumedQuote = true
            case .listItem(let indent):
                // A blank line leaves a list item open but closes a blockquote,
                // which is the whole reason the two are matched differently.
                if !blank {
                    guard let stop = consumeIndent(units, from: cursor, column: column,
                                                   columns: indent)
                    else { break matching }
                    cursor = stop.index
                    column = stop.column
                }
            }
            depth += 1
            levelStart.append(cursor)
            levelColumn.append(column)
        }
        // Whatever did not match has closed, and its scanner state with it.
        if depth < state.containers.count {
            state.containers.removeSubrange(depth...)
            state.scans.removeSubrange((depth + 1)...)
        }

        // 2. Open whatever this line starts, innermost last.
        opening: while !isLeafBlock(state.scans[depth].block) {
            guard let probe = markerProbe(units, from: cursor, column: column) else { break opening }
            if units[probe.index] == 0x3E {                                   // '>'
                var end = probe.index + 1
                var endColumn = probe.column + 1
                if end < units.count, units[end] == 0x20 || units[end] == 0x09 {
                    endColumn = advance(column: endColumn, over: units[end])
                    end += 1
                }
                peeled.prefixes.append(cursor..<end)
                cursor = end
                column = endColumn
                peeled.consumedQuote = true
                state.containers.append(.quote)
                state.scans.append(LineScanner.ScanState())
                depth += 1
                levelStart.append(cursor)
                levelColumn.append(column)
                continue
            }
            // §6.2's inviolable row, and CommonMark's own precedence: a
            // thematic break beats a list marker, which is what keeps `- - -`
            // and `* * *` whole-line structural rather than a bullet plus text.
            if isThematicBreak(units, from: probe.index) { break opening }
            guard let end = listMarker(units, from: probe.index) else { break opening }
            peeled.prefixes.append(cursor..<end)
            let endColumn = columns(units, from: probe.index, to: end, startingAt: probe.column)
            cursor = end
            column = endColumn
            peeled.openedList = true
            state.containers.append(.listItem(indent: endColumn - levelColumn[depth]))
            state.scans.append(LineScanner.ScanState())
            depth += 1
            levelStart.append(cursor)
            levelColumn.append(column)
        }

        // 3. Advance every open level. Only the deepest one's answer describes
        //    the content, but the outer ones have to keep up or a container
        //    that closes later resumes from a stale state.
        peeled.contentStart = cursor
        peeled.paragraphOpen = state.scans[depth].paragraphOpen
        var entry = BlockState.none
        for level in 0...depth {
            let body = levelStart[level] == 0
                ? line.text
                : String(decoding: units[levelStart[level]...], as: UTF16.self)
            let reported = LineScanner.step(&state.scans[level], line: body,
                                            insideFrontMatter: false)
            if level == depth { entry = reported }
        }
        peeled.state = entry
        return peeled
    }

    /// Up to three columns of slack, then `>` — CommonMark's blockquote marker.
    private static func quoteMarker(
        _ units: [UInt16], from start: Int, column: Int
    ) -> (index: Int, column: Int)? {
        guard let probe = markerProbe(units, from: start, column: column),
              units[probe.index] == 0x3E
        else { return nil }
        var end = probe.index + 1
        var endColumn = probe.column + 1
        if end < units.count, units[end] == 0x20 || units[end] == 0x09 {
            endColumn = advance(column: endColumn, over: units[end])
            end += 1
        }
        return (end, endColumn)
    }

    /// The first non-blank character, provided it is within CommonMark's three
    /// columns of slack. Four columns is indented code, and peeling a marker
    /// out of it would turn a code line into a list.
    private static func markerProbe(
        _ units: [UInt16], from start: Int, column: Int
    ) -> (index: Int, column: Int)? {
        var index = start
        var current = column
        while index < units.count, units[index] == 0x20 || units[index] == 0x09 {
            current = advance(column: current, over: units[index])
            index += 1
        }
        guard index < units.count, current - column <= 3 else { return nil }
        return (index, current)
    }

    /// Consumes exactly `columns` columns of leading whitespace, or fails.
    private static func consumeIndent(
        _ units: [UInt16], from start: Int, column: Int, columns: Int
    ) -> (index: Int, column: Int)? {
        var index = start
        var current = column
        while current - column < columns, index < units.count,
              units[index] == 0x20 || units[index] == 0x09 {
            current = advance(column: current, over: units[index])
            index += 1
        }
        guard current - column >= columns else { return nil }
        return (index, current)
    }

    /// Tabs advance to the next multiple of four, as CommonMark requires.
    private static func advance(column: Int, over unit: UInt16) -> Int {
        unit == 0x09 ? column + 4 - (column % 4) : column + 1
    }

    private static func columns(
        _ units: [UInt16], from start: Int, to end: Int, startingAt column: Int
    ) -> Int {
        var current = column
        for index in start..<min(end, units.count) {
            current = advance(column: current, over: units[index])
        }
        return current
    }

    static func isBlank(_ units: [UInt16], from start: Int) -> Bool {
        for index in start..<units.count where units[index] != 0x20 && units[index] != 0x09 {
            return false
        }
        return true
    }

    // MARK: - One line

    /// One line's contexts, given the block state it *begins* in. §6.5's live
    /// marks ride §5.2's incremental pass, which already tracks that state —
    /// without it a mark inside a fence would be misclassified as prose.
    ///
    /// This form peels containers from a fresh stack, so it sees `> ---` and
    /// `* ---` as structural but cannot know a fence was opened inside a
    /// blockquote three lines above. Callers that carry state across lines
    /// should use the `container:` form, which can.
    public static func spans(
        line text: String, state: BlockState, inFrontMatter: Bool,
        paragraphOpen: Bool = false, start: Int = 0
    ) -> [ContextSpan] {
        var container = ContainerState(root: state, paragraphOpen: paragraphOpen)
        return spans(line: text, container: &container, inFrontMatter: inFrontMatter, start: start)
    }

    /// One line's contexts, advancing the caller's carried container state.
    ///
    /// The state is advanced even for a blank line and even when the line
    /// yields no spans: a blank line closes a blockquote, and a caller that
    /// skipped it would keep the quote open for the rest of the document.
    public static func spans(
        line text: String, container: inout ContainerState, inFrontMatter: Bool, start: Int = 0
    ) -> [ContextSpan] {
        let units = Array(text.utf16)
        let line = Line(text: text, units: units, start: start)
        let peeled = peel(line, state: &container, inFrontMatter: inFrontMatter)
        return classify(line, peeled: peeled)
    }

    /// Carries the container state over a line without classifying it — what
    /// §5.2's catch-up loop needs, where the state machine has to keep up but
    /// nothing is painted.
    public static func advance(
        _ container: inout ContainerState, line text: String, inFrontMatter: Bool
    ) {
        let units = Array(text.utf16)
        _ = peel(Line(text: text, units: units, start: 0), state: &container,
                 inFrontMatter: inFrontMatter)
    }

    private static func classify(_ line: Line, peeled: Peeled) -> [ContextSpan] {
        guard !line.units.isEmpty else { return [] }
        let start = peeled.contentStart
        let content = start..<line.units.count

        // A front-matter fence is structural; the body between the fences is
        // front matter (§6.2 gives them different rules).
        if peeled.state == .frontMatter {
            return [span(line, 0..<line.units.count,
                         isFence(line.units, from: 0) ? .structural : .frontMatter)]
        }

        var spans = peeled.prefixes.map { span(line, $0, .structural) }

        switch peeled.state {
        case .fence:
            // The opening and closing fence lines are structural; the body is
            // code. `LineScanner` reports the state a line *begins* in, so an
            // opening fence still reads `.none` and is handled below.
            spans.append(span(line, content,
                              isFence(line.units, from: start) ? .structural : .code))
            return spans
        case .indentedCode:
            spans.append(span(line, content, .code))
            return spans
        case .htmlBlock:
            spans.append(contentsOf: htmlSpans(line, from: start))
            return spans
        case .none, .frontMatter:
            break
        }

        // Whole-line structural forms, tested on the content rather than the
        // raw line. Getting these wrong is how a `---` becomes an em dash and
        // takes a thematic break, a table or a setext heading with it.
        // A setext underline is the one shape a line-local pass cannot see on
        // its own — `--` under a paragraph is a heading, `--` anywhere else is
        // a paragraph of its own and §6.2 wants its en dash — so it is asked
        // only where a paragraph is open, exactly as §5.1 does.
        if isFence(line.units, from: start) || isThematicBreak(line.units, from: start)
            || (peeled.paragraphOpen && isSetextUnderline(line.units, from: start))
            || isTableDelimiter(line.units, from: start) {
            spans.append(span(line, content, .structural))
            return spans
        }

        // A reference definition is a whole-line form with its own title rule —
        // but only where a block can start. A paragraph continuation beginning
        // `[x]:` is prose, and treating it as a definition straightened the
        // author's own curly quotes and skipped the line's real repairs. The
        // preprocessor has carried the same guard since §3.1.
        if !peeled.paragraphOpen, let definition = referenceDefinition(line, from: start) {
            return spans + definition
        }

        var cursor = start
        // A callout tag sits immediately after the arrow (§3.3).
        if peeled.consumedQuote, let tag = calloutTag(line, from: cursor) {
            spans.append(span(line, cursor..<tag, .address))
            cursor = tag
        }
        // A task box is machinery, not prose.
        if peeled.openedList, let box = taskBox(line.units, from: cursor) {
            spans.append(span(line, cursor..<box, .structural))
            cursor = box
        }
        if let hashes = headingMarker(line.units, from: cursor) {
            spans.append(span(line, cursor..<hashes, .structural))
            cursor = hashes
        }
        spans.append(contentsOf: inlineSpans(line, from: cursor))
        return spans
    }

    /// An ATX heading's hashes, which are structural; the text after them is
    /// prose.
    static func headingMarker(_ units: [UInt16], from start: Int) -> Int? {
        var probe = start
        while probe < units.count, units[probe] == 0x20 || units[probe] == 0x09 { probe += 1 }
        guard probe < units.count, units[probe] == 0x23 else { return nil }        // '#'
        var end = probe
        while end < units.count, units[end] == 0x23 { end += 1 }
        guard end - probe <= 6 else { return nil }
        guard end == units.count || units[end] == 0x20 || units[end] == 0x09 else { return nil }
        return end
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
                // Comments, processing instructions, declarations and CDATA
                // come first: `<!--` fails both recognisers below, so it used
                // to fall through to prose and `!--` was read as a two-hyphen
                // dash run. `<!-- TODO -- fix later -->` became
                // `<!– TODO – fix later –>`, destroying the htmlBlock and
                // publishing the hidden text — verified on HEAD 7b79214, and
                // idempotent, so a second run did not repair it.
                if let end = htmlDeclaration(units, from: cursor) {
                    closeProse(cursor)
                    spans.append(span(line, cursor..<end, .address))
                    cursor = end
                    proseStart = cursor
                    continue
                }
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

    /// CommonMark's HTML comment, processing instruction, declaration and CDATA
    /// forms — the same openers `LineScanner.opensHTMLBlock` already knows, so
    /// the block scanner and the lexer agree about what a `<!--` is.
    ///
    /// An unterminated opener claims the rest of the line. A comment opened on
    /// one line and closed on another is an HTML *block*, and every line of it
    /// has to stay out of the dash rule's way; claiming only as far as a `-->`
    /// that is not there would put the opening line back into prose.
    static func htmlDeclaration(_ units: [UInt16], from start: Int) -> Int? {
        guard start + 1 < units.count else { return nil }
        if units[start + 1] == 0x3F {                                       // <?
            return terminator(units, from: start + 2, closing: [0x3F, 0x3E]) ?? units.count
        }
        guard units[start + 1] == 0x21 else { return nil }                  // <!
        if matches(units, at: start + 2, [0x2D, 0x2D]) {                    // <!--
            return terminator(units, from: start + 4, closing: [0x2D, 0x2D, 0x3E]) ?? units.count
        }
        if matches(units, at: start + 2, Array("[CDATA[".utf16)) {
            return terminator(units, from: start + 9, closing: [0x5D, 0x5D, 0x3E]) ?? units.count
        }
        // A declaration is `<!` plus a name. Without the letter, prose
        // containing a stray `<!` would be blanketed to the end of the line and
        // its real repairs skipped.
        guard start + 2 < units.count, isLetter(units[start + 2]) else { return nil }
        return terminator(units, from: start + 3, closing: [0x3E]) ?? units.count
    }

    static func matches(_ units: [UInt16], at start: Int, _ pattern: [UInt16]) -> Bool {
        guard start + pattern.count <= units.count else { return false }
        for offset in pattern.indices where units[start + offset] != pattern[offset] { return false }
        return true
    }

    /// One past the first occurrence of `closing`, or nil.
    static func terminator(_ units: [UInt16], from start: Int, closing: [UInt16]) -> Int? {
        var probe = max(0, start)
        while probe + closing.count <= units.count {
            if matches(units, at: probe, closing) { return probe + closing.count }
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
                guard let close = matchingQuote(units, from: probe) else {
                    // An unmatched quote is an ordinary character in a tag, not
                    // a reason to abandon the tag: bailing here dropped the
                    // whole construct into prose, where its apostrophe was
                    // curled and the tag stopped parsing.
                    probe += 1
                    continue
                }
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
        //
        // A quote only opens a *title* where CommonMark puts one: after
        // whitespace, with its mate closing just before the `)`. Anything else
        // is part of the destination. Treating the first quote as a title
        // opener and abandoning the whole construct when it had no mate is how
        // `[d](https://x.test/O'Brien)` fell through to prose and shipped as
        // `O’Brien` — a broken href, verified through `MarkdownPipeline.render`
        // on HEAD 7b79214.
        var titleStart: Int?
        var titleEnd: Int?
        var scan = probe + 1
        while scan < units.count {
            if units[scan] == 0x5C { scan += 2; continue }
            if units[scan] == 0x29 { break }                                      // ')'
            if isQuote(units[scan]), titleStart == nil, scan > probe + 1,
               isSpace(units[scan - 1]), let close = matchingQuote(units, from: scan),
               endsConstruct(units, after: close) {
                titleStart = scan
                titleEnd = close
                scan = close + 1
                continue
            }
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

    static func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }

    /// Whether nothing but whitespace stands between a closing title quote and
    /// the `)` that ends the link.
    static func endsConstruct(_ units: [UInt16], after close: Int) -> Bool {
        var probe = close + 1
        while probe < units.count, isSpace(units[probe]) { probe += 1 }
        return probe < units.count && units[probe] == 0x29
    }

    /// `[label]: destination "title"` — a whole-line form.
    static func referenceDefinition(_ line: Line, from start: Int) -> [ContextSpan]? {
        let units = line.units
        var probe = start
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
            return [span(line, start..<afterColon, .address)]
                + inlineSpans(line, from: afterColon)
        }

        var spans: [ContextSpan] = []
        spans.append(span(line, start..<afterColon, .address))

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

    /// A line inside an HTML block: the markup is machinery, the attribute
    /// values are §6.2's own context.
    ///
    /// It used to recognise a tag only where the tag *ended* the line, so an
    /// indented `<a href="…">` inside a block was blanketed `.address` and its
    /// attributes were never repaired.
    private static func htmlSpans(_ line: Line, from start: Int) -> [ContextSpan] {
        var spans: [ContextSpan] = []
        var cursor = start
        var plainStart = start
        while cursor < line.units.count {
            if line.units[cursor] == 0x3C {                                       // '<'
                if let end = htmlDeclaration(line.units, from: cursor) {
                    cursor = end
                    continue
                }
                if let tag = htmlTag(line, from: cursor) {
                    if cursor > plainStart {
                        spans.append(span(line, plainStart..<cursor, .address))
                    }
                    spans.append(contentsOf: tag.spans)
                    cursor = tag.end
                    plainStart = cursor
                    continue
                }
            }
            cursor += 1
        }
        if plainStart < line.units.count {
            spans.append(span(line, plainStart..<line.units.count, .address))
        }
        return spans
    }

    // MARK: - Whole-line shapes

    /// Each of these is asked about the line's *content* — what is left once
    /// the container prefixes are peeled — so `> ---` and `1. ---` are as
    /// structural as a bare `---`.

    static func isFence(_ units: [UInt16], from start: Int = 0) -> Bool {
        var probe = start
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

    static func isThematicBreak(_ units: [UInt16], from start: Int = 0) -> Bool {
        var count = 0
        var marker: UInt16?
        guard start < units.count else { return false }
        for index in start..<units.count {
            let unit = units[index]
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

    static func isSetextUnderline(_ units: [UInt16], from start: Int = 0) -> Bool {
        var probe = start
        while probe < units.count, units[probe] == 0x20 { probe += 1 }
        guard probe < units.count, units[probe] == 0x3D || units[probe] == 0x2D else { return false }
        let marker = units[probe]
        while probe < units.count, units[probe] == marker { probe += 1 }
        while probe < units.count, units[probe] == 0x20 { probe += 1 }
        return probe == units.count
    }

    /// A GFM delimiter row needs a pipe as well as a dash. Without that check a
    /// line whose content is just `--` — a list item reading `* --`, say —
    /// counted as a delimiter row and its dash was left alone, where cmark sees
    /// ordinary prose and §6.2 asks for an en dash.
    static func isTableDelimiter(_ units: [UInt16], from start: Int = 0) -> Bool {
        var sawDash = false
        var sawPipe = false
        guard start < units.count else { return false }
        for index in start..<units.count {
            switch units[index] {
            case 0x2D: sawDash = true
            case 0x7C: sawPipe = true
            case 0x3A, 0x20, 0x09: continue
            default: return false
            }
        }
        return sawDash && sawPipe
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
