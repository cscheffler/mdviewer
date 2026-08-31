import AppKit

/// Paints the source pane, incrementally (§5.2).
///
/// Not driven by the AST: waiting on the debounced parse would make typing feel
/// laggy, so this is a synchronous line-oriented pass on every edit. What makes
/// that affordable is the per-line state cache — an edit re-scans forward only
/// until the recomputed state matches what was already there.
@MainActor
final class SourceHighlighter {
    /// Everything one line carries to the next.
    ///
    /// §5.2's scanner state, and — only while §6.5's marks are on — the
    /// container stack the typography lexer needs. Both, because §5.2's
    /// convergence rule is only sound if the comparison covers everything the
    /// next line depends on: with the container stack outside it, toggling a
    /// fence *inside a blockquote* would leave every mark below it stale.
    struct Carried: Equatable {
        var scan = LineScanner.ScanState()
        var containers = RepairLexer.ContainerState()
    }

    /// The state each line *begins* in, or nil where it is not known.
    ///
    /// Optional rather than defaulted: a line spliced in by an edit has no
    /// state yet, and a default-valued placeholder is indistinguishable from a
    /// legitimately converged one — so the scan would stop at the first
    /// inserted line and leave the rest of the document stale.
    private var states: [Carried?] = []

    /// §6.5's live marks, or nil when the toggle is off. Held here because the
    /// marks ride this pass — they need the same per-line entry state, without
    /// which a mark inside a fence would be misclassified as prose.
    var typographyRules: TypographyRules?

    /// §6.5's ignore list, from the §9.1 record of whichever document this is.
    /// It was hard-coded empty, so an occurrence the reader had explicitly
    /// ignored went on being marked for the rest of the session.
    var typographyIgnores: [IgnoredSubstitution] = []
    private var lineStarts: [Int] = []
    private var frontMatterEnd: Int?

    /// The storage length `lineStarts` was built for. Every edit says how much
    /// it changed the length; when that does not add up, edits were made with
    /// no editor bound and splicing would misalign every line below.
    private var modelLength = -1

    /// The first line that may not carry current attributes — a watermark, not
    /// a leftover. Lines past the visible range are settled across later
    /// run-loop turns (§5.2), and an edit that lands while that is still
    /// running must not lose the knowledge that the tail was never painted:
    /// converging proves the states below match, not that anything drew them.
    private var pendingFrom: Int?
    private var settleTask: Task<Void, Never>?

    /// Whether any line is still waiting to be painted off-screen (§5.2).
    var hasPendingLines: Bool { pendingFrom != nil }

    /// Lines repainted by the most recent synchronous pass. The convergence
    /// rule of §5.2 is only worth having if it actually stops early, and that
    /// is invisible from the outside without this.
    private(set) var linesScannedLastPass = 0

    /// How long one off-screen chunk may hold the main actor before yielding:
    /// half a frame at 60 Hz. A fixed line count cannot bound this — 500 lines
    /// of prose and 500 lines of a wide table are two orders of magnitude
    /// apart — and the §12 keystroke budget is the whole frame, not this (§5.2).
    private static let settleBudget: UInt64 = 8_000_000  // ns

    // MARK: - Entry points

    /// Whether the next `rebuild` repaints or reuses what is already in the
    /// storage. `Editor` asks before stamping the base attributes on: that
    /// flattens the storage to one run, which would wipe the very colouring
    /// the cache exists to keep across a tab switch (§2.4, §5).
    func needsFullPass(for storage: NSTextStorage) -> Bool {
        states.isEmpty || modelLength != storage.length
    }

    func rebuild(_ storage: NSTextStorage, visible: NSRange) {
        linesScannedLastPass = 0
        guard needsFullPass(for: storage) else {
            // The document is unchanged and already painted, so a tab switch
            // costs nothing (§2.4) — but a tail the first pass never reached
            // still has to be finished.
            if pendingFrom != nil { scheduleSettle(storage) }
            return
        }
        settleTask?.cancel()
        let text = storage.string as NSString
        lineStarts = Self.lineStarts(in: text)
        modelLength = text.length
        states = Array(repeating: nil, count: lineStarts.count)
        if !states.isEmpty { states[0] = Carried() }
        frontMatterEnd = Self.frontMatterClose(text, starts: lineStarts)
        pendingFrom = lineStarts.isEmpty ? nil : 0
        scan(from: 0, through: 0, stopAfter: lastVisibleLine(visible, in: text),
             storage: storage, text: text, batching: true)
    }

    /// Called from `didProcessEditing`, which is already inside the storage's
    /// own transaction — opening another there is not allowed.
    ///
    /// `range` is the *whole* edited range, not just where it started: a paste
    /// rewrites every line it covers, and a scan that treats only the first of
    /// them as edited converges inside its own edit and leaves the rest of the
    /// pasted text unpainted (§5.2).
    func edited(
        _ storage: NSTextStorage, range: NSRange, changeInLength delta: Int, visible: NSRange
    ) {
        let text = storage.string as NSString
        guard !states.isEmpty, !lineStarts.isEmpty, modelLength + delta == text.length,
              range.location <= modelLength, NSMaxRange(range) <= text.length
        else {
            states = []
            rebuild(storage, visible: visible)
            return
        }
        refresh(storage, text: text, edit: range, delta: delta, visible: visible)
    }

    /// Drops the cache. `Document.replaceText` swaps the whole buffer for an
    /// external reload (§9.3) — the one edit that can happen while no editor
    /// is bound, and so the one the splice above never sees.
    func invalidate() {
        settleTask?.cancel()
        states = []
        lineStarts = []
        frontMatterEnd = nil
        modelLength = -1
        pendingFrom = nil
    }

    // MARK: - The pass

    private func refresh(
        _ storage: NSTextStorage, text: NSString, edit: NSRange, delta: Int, visible: NSRange
    ) {
        settleTask?.cancel()

        let firstEdited = lineIndex(containing: min(edit.location, max(modelLength - 1, 0)))
        // The line above the edit anchors the splice. Its start is the one
        // position a CRLF joined across the edit could otherwise invalidate,
        // and starting the scan there is also what repaints a setext title
        // whose underline was just typed or deleted (§5.1).
        let anchor = max(0, firstEdited - 1)
        let newEnd = NSMaxRange(edit)
        let oldEnd = newEnd - delta

        var inserted: [Int] = []
        Self.appendStarts(text, after: lineStarts[anchor], through: newEnd, into: &inserted)

        var dropEnd = anchor + 1
        while dropEnd < lineStarts.count, lineStarts[dropEnd] <= oldEnd { dropEnd += 1 }

        lineStarts.replaceSubrange((anchor + 1)..<dropEnd, with: inserted)
        states.replaceSubrange((anchor + 1)..<dropEnd,
                               with: Array(repeating: Carried?.none,
                                           count: inserted.count))
        for index in (anchor + 1 + inserted.count)..<lineStarts.count {
            lineStarts[index] += delta
        }
        modelLength = text.length

        // Every line the edit rewrote, so the convergence rule cannot stop
        // inside the edit itself — nor, when the edit added no line break at
        // all, one line above it.
        let lastEdited = min(max(firstEdited, anchor + inserted.count), lineStarts.count - 1)

        var first = anchor
        var through = lastEdited
        let previousFrontMatter = frontMatterEnd
        if firstEdited < LineScanner.frontMatterScanLimit {
            frontMatterEnd = Self.frontMatterClose(text, starts: lineStarts)
        }
        if frontMatterEnd != previousFrontMatter {
            // The block's extent decides how every line inside it is painted,
            // and the lines *above* the edit are as affected as the ones
            // below. Front matter is bounded, so restarting at line 0 is cheap.
            first = 0
            through = max(through,
                          min(max(previousFrontMatter ?? 0, frontMatterEnd ?? 0),
                              lineStarts.count - 1))
        }

        scan(from: first, through: through, stopAfter: lastVisibleLine(visible, in: text),
             storage: storage, text: text, batching: false)
    }

    /// Paints from `first` until the carried state matches a known cached one
    /// past `through`, the visible range runs out, or the document ends.
    private func scan(
        from first: Int, through lastEdited: Int, stopAfter: Int, deadline: UInt64? = nil,
        storage: NSTextStorage, text: NSString, batching: Bool, arming: Bool = true
    ) {
        guard !lineStarts.isEmpty, first < lineStarts.count else { return }
        // A line spliced in by an edit — or one the settle pass has not reached
        // yet — has no state, so back up to the last line that has one:
        // starting from a default state would paint the inside of a fenced
        // block as prose.
        var known = first
        while known > 0, states[known] == nil { known -= 1 }

        linesScannedLastPass = 0
        if batching { storage.beginEditing() }

        var carry = states[known] ?? Carried()
        // Catching up costs the state machine, not the painter: those lines
        // are the settle pass's to draw, and a keystroke must not pay for how
        // far the last pass happened to get (§12).
        while known < first {
            states[known] = carry
            advance(&carry, line: text.substring(with: lineRange(known, in: text)),
                    inFrontMatter: frontMatterEnd.map { known < $0 } ?? false)
            known += 1
        }

        let start = first
        var line = start
        var last = start
        var converged = false
        var reachedEnd = false

        while true {
            states[line] = carry
            let range = lineRange(line, in: text)
            let body = text.substring(with: range)
            let paragraphOpen = carry.scan.paragraphOpen
            let inFrontMatter = frontMatterEnd.map { line < $0 } ?? false
            let entry = LineScanner.step(&carry.scan, line: body, insideFrontMatter: inFrontMatter)
            let tokens = MarkdownTokenizer.tokens(for: body, state: entry,
                                                  paragraphOpen: paragraphOpen)
            apply(tokens, body: range, extent: lineExtent(line, in: text), in: storage)
            if let typographyRules {
                markTypography(body, container: &carry.containers, inFrontMatter: inFrontMatter,
                               rules: typographyRules, at: range, in: storage, text: text)
            }
            // A setext underline turns the line above it into a heading, which
            // a line-local tokenizer cannot see when that line is scanned.
            if paragraphOpen, entry.isNone, line > 0, LineScanner.isSetextUnderline(body) {
                repaintSetextTitle(above: line, in: storage, text: text)
            }
            last = line
            linesScannedLastPass += 1

            let next = line + 1
            guard next < lineStarts.count else { reachedEnd = true; break }

            // Convergence: past the edit, and the carried state matches a
            // *known* cached one, so nothing below can have changed — unless
            // the next line is a setext underline, whose painting reaches back
            // to the line just painted.
            if next > lastEdited, let cached = states[next], cached == carry,
               !(carry.scan.paragraphOpen
                 && LineScanner.isSetextUnderline(text.substring(with: lineRange(next, in: text)))) {
                converged = true
                break
            }
            states[next] = carry
            line = next
            if line > stopAfter { break }
            if let deadline, line & 0x3F == 0, DispatchTime.now().uptimeNanoseconds > deadline {
                break
            }
        }

        if batching { storage.endEditing() }

        // Where the painted prefix now ends.
        //
        // Convergence proves the states below match, not that anything ever
        // drew them: on a document whose tail was never painted it must go on
        // painting, or that tail stays in unattributed 12-point Helvetica for
        // good — there is no scroll hook to rescue it (§5.2). Only a pass that
        // began with nothing outstanding may stop on convergence.
        let previous = pendingFrom
        let reached = last + 1
        if let previous, previous < start {
            pendingFrom = previous                  // a gap above this pass survives it
        } else if previous == nil, converged || reachedEnd {
            pendingFrom = nil                       // everything below is painted and consistent
        } else {
            pendingFrom = reached < lineStarts.count ? reached : nil
        }
        // The settle pass loops on its own; re-arming from inside it would
        // cancel the very task that is running.
        if arming, pendingFrom != nil { scheduleSettle(storage) }
    }

    /// Carries a line's state forward without painting it.
    private func advance(_ carry: inout Carried, line: String, inFrontMatter: Bool) {
        _ = LineScanner.step(&carry.scan, line: line, insideFrontMatter: inFrontMatter)
        if typographyRules != nil {
            RepairLexer.advance(&carry.containers, line: line, inFrontMatter: inFrontMatter)
        }
    }

    /// Repaints the paragraph line above a setext underline as the heading it
    /// turns out to be (§5.1).
    ///
    /// `apply` uses `setAttributes` — replace, not merge — so this wipes
    /// whatever §6.5 painted on that line one iteration earlier, and the marks
    /// on a setext title simply vanished. They are put back here, from the
    /// title line's own carried state.
    private func repaintSetextTitle(above line: Int, in storage: NSTextStorage, text: NSString) {
        let body = lineRange(line - 1, in: text)
        let extent = lineExtent(line - 1, in: text)
        let title = text.substring(with: body)
        apply(MarkdownTokenizer.setextTitleTokens(for: title),
              body: body, extent: extent, in: storage)
        guard let typographyRules else { return }
        var container = states[line - 1]?.containers ?? RepairLexer.ContainerState()
        markTypography(title, container: &container,
                       inFrontMatter: frontMatterEnd.map { line - 1 < $0 } ?? false,
                       rules: typographyRules, at: body, in: storage, text: text)
    }

    /// One `setAttributes` per run, over runs that partition the line.
    ///
    /// The tokens overlap — a heading's text is one token, its emphasis
    /// another — so they are merged into one dictionary per run first. Layering
    /// them with `addAttributes` instead splits the storage's run array once
    /// per token, which is quadratic in the runs it already holds: that is
    /// where a 5 MB tab switch spent four seconds (§12).
    private func apply(
        _ tokens: [SourceToken], body: NSRange, extent: NSRange, in storage: NSTextStorage
    ) {
        // The empty line a trailing terminator leaves behind holds no
        // characters to attribute.
        guard extent.length > 0 else { return }
        if tokens.isEmpty {
            storage.setAttributes(Editor.baseAttributes, range: extent)
            return
        }

        var cuts: [Int] = [0, body.length]
        for token in tokens {
            cuts.append(min(max(token.range.location, 0), body.length))
            cuts.append(min(max(NSMaxRange(token.range), 0), body.length))
        }
        cuts.sort()

        var index = 0
        while index + 1 < cuts.count {
            let from = cuts[index]
            let to = cuts[index + 1]
            index += 1
            guard to > from else { continue }
            var attributes = Editor.baseAttributes
            for token in tokens
            where token.range.location <= from && NSMaxRange(token.range) >= to {
                attributes.merge(SourceTheme.attributes(for: token.kind)) { _, new in new }
            }
            storage.setAttributes(attributes,
                                  range: NSRange(location: body.location + from, length: to - from))
        }

        // The terminator carries base attributes and nothing else: a code
        // background would otherwise stretch to the trailing edge, and a
        // character with no font at all falls back to 12-point Helvetica and
        // changes the line's height (§5).
        let tail = NSMaxRange(body)
        if NSMaxRange(extent) > tail {
            storage.setAttributes(Editor.baseAttributes,
                                  range: NSRange(location: tail, length: NSMaxRange(extent) - tail))
        }
    }

    /// §6.5. Layered *over* §5.1's attributes rather than replacing them: the
    /// reader still needs to see that a quote is inside a code span while being
    /// told the tool would change it.
    private func markTypography(
        _ body: String, container: inout RepairLexer.ContainerState, inFrontMatter: Bool,
        rules: TypographyRules, at range: NSRange, in storage: NSTextStorage, text: NSString
    ) {
        let marks = LiveMarks.ranges(
            line: body, container: &container, inFrontMatter: inFrontMatter,
            rules: rules, ignores: typographyIgnores,
            neighbourhood: neighbourhood(of: range, in: text))
        for mark in marks {
            let absolute = NSRange(location: range.location + mark.location, length: mark.length)
            guard NSMaxRange(absolute) <= storage.length else { continue }
            storage.addAttributes(LiveMarks.attributes, range: absolute)
        }
    }

    /// The text either side of a line, so §6.5's content-keyed ignores match
    /// the keys the whole-document command computed. Built only when there is
    /// an ignore to match: it is an allocation per line, and §12's keystroke
    /// budget has no room for one nobody needs.
    private func neighbourhood(of line: NSRange, in text: NSString) -> LiveMarks.Neighbourhood? {
        guard !typographyIgnores.isEmpty else { return nil }
        let lower = max(0, line.location - LiveMarks.context)
        let upper = min(text.length, NSMaxRange(line) + LiveMarks.context)
        let slice = text.substring(with: NSRange(location: lower, length: upper - lower))
        return LiveMarks.Neighbourhood(units: Array(slice.utf16),
                                       lineStart: line.location - lower)
    }

    /// Finishes off-screen lines in chunks, yielding between them.
    private func scheduleSettle(_ storage: NSTextStorage) {
        settleTask?.cancel()
        settleTask = Task { [weak self, weak storage] in
            while true {
                await Task.yield()
                guard !Task.isCancelled, let self, let storage,
                      let from = self.pendingFrom else { return }
                guard from < self.lineStarts.count else { self.pendingFrom = nil; return }
                let text = storage.string as NSString
                // No convergence rule here: matching states prove the lines
                // below are consistent, not that anything ever drew them —
                // and drawing them is precisely this pass's job (§5.2).
                self.scan(from: from, through: self.lineStarts.count,
                          stopAfter: self.lineStarts.count,
                          deadline: DispatchTime.now().uptimeNanoseconds + Self.settleBudget,
                          storage: storage, text: text, batching: true, arming: false)
                // Stopping where it started would spin the main actor for as
                // long as the document is open; there is nothing more this can
                // do for those lines.
                if self.pendingFrom == nil || self.pendingFrom == from {
                    self.pendingFrom = nil
                    return
                }
            }
        }
    }

    // MARK: - Line lookup for scroll sync (§7.1)

    /// The line table is already maintained per edit, so §7 reads it rather
    /// than recomputing newline positions on every scroll event.
    var lineCount: Int { lineStarts.count }

    func lineIndex(forCharacter location: Int) -> Int {
        guard !lineStarts.isEmpty else { return 0 }
        return lineIndex(containing: location)
    }

    func characterOffset(ofLine line: Int) -> Int? {
        guard lineStarts.indices.contains(line) else { return nil }
        return lineStarts[line]
    }

    // MARK: - Line geometry

    /// The line's text, without its terminator.
    private func lineRange(_ index: Int, in text: NSString) -> NSRange {
        Self.lineRange(index, starts: lineStarts, in: text)
    }

    /// The line's text *and* its terminator — what the paint has to cover, so
    /// that no character in the document is left without base attributes.
    private func lineExtent(_ index: Int, in text: NSString) -> NSRange {
        let start = lineStarts[index]
        let end = index + 1 < lineStarts.count ? lineStarts[index + 1] : text.length
        return NSRange(location: start, length: max(0, end - start))
    }

    static func lineRange(_ index: Int, starts: [Int], in text: NSString) -> NSRange {
        let start = starts[index]
        var end = index + 1 < starts.count ? starts[index + 1] : text.length
        // Terminators are excluded: CRLF is two units, a lone LF or CR one,
        // and the final line has none.
        if index + 1 < starts.count {
            if end > start, text.character(at: end - 1) == 0x0A { end -= 1 }
            if end > start, text.character(at: end - 1) == 0x0D { end -= 1 }
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private func lineIndex(containing location: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= location { low = mid } else { high = mid - 1 }
        }
        return max(0, low)
    }

    /// Clamped to the length rather than the last character, so that a
    /// viewport reaching the end of the buffer includes the empty line a
    /// trailing terminator leaves behind — otherwise a fully painted document
    /// still reports work outstanding for ever.
    private func lastVisibleLine(_ visible: NSRange, in text: NSString) -> Int {
        lineIndex(containing: min(NSMaxRange(visible), text.length))
    }

    /// Every line start in the text.
    ///
    /// Breaks on LF, CRLF and a lone CR, the same three `LineScanner.split`
    /// honours. Splitting on LF alone left a CR inside the line body, where it
    /// stopped a CRLF fence from ever closing and painted the rest of the file
    /// as code — while the preview, which uses the scanner, disagreed (§13).
    static func lineStarts(in text: NSString) -> [Int] {
        var starts = [0]
        appendStarts(text, after: 0, through: text.length, into: &starts)
        return starts
    }

    /// Appends every line start strictly after `lo` and at most `hi`.
    ///
    /// Chunked through `getCharacters`: one Objective-C message per character
    /// costs more than the scan itself on a multi-megabyte document.
    static func appendStarts(_ text: NSString, after lo: Int, through hi: Int, into out: inout [Int]) {
        let end = min(hi, text.length)
        guard lo < end else { return }
        var buffer = [unichar](repeating: 0, count: 8192)
        var cursor = lo
        // The LF of a CRLF, which is not a break of its own.
        var skip = -1

        while cursor < end {
            let count = min(buffer.count, end - cursor)
            let chunkStart = cursor
            buffer.withUnsafeMutableBufferPointer { raw in
                let base = raw.baseAddress!
                text.getCharacters(base, range: NSRange(location: chunkStart, length: count))
                var index = 0
                while index < count {
                    let unit = base[index]
                    if unit == 0x0A {
                        let position = chunkStart + index
                        if position != skip, position + 1 <= hi { out.append(position + 1) }
                    } else if unit == 0x0D {
                        let position = chunkStart + index
                        let following = position + 1 < text.length
                            ? text.character(at: position + 1) : 0
                        if following == 0x0A {
                            skip = position + 1
                            if position + 2 <= hi { out.append(position + 2) }
                        } else if position + 1 <= hi {
                            out.append(position + 1)
                        }
                    }
                    index += 1
                }
            }
            cursor += count
        }
    }

    /// The 1-indexed closing line of a valid front-matter block, or nil.
    ///
    /// `LineScanner`'s decision, not a second one that can disagree with it:
    /// its `looksLikeFrontMatter` validation is what keeps a document opening
    /// with a thematic break from greying everything down to the next `---` as
    /// metadata, and its 200-line limit is what keeps an unclosed `---` from
    /// costing a full-file scan on every keystroke (§13).
    static func frontMatterClose(_ text: NSString, starts: [Int]) -> Int? {
        guard !starts.isEmpty,
              text.substring(with: lineRange(0, starts: starts, in: text)) == "---"
        else { return nil }
        let limit = min(starts.count, LineScanner.frontMatterScanLimit)
        var bodies: [String] = ["---"]
        bodies.reserveCapacity(limit)
        for index in 1..<limit {
            bodies.append(text.substring(with: lineRange(index, starts: starts, in: text)))
        }
        return LineScanner.frontMatterClose(bodies)
    }
}
