import AppKit

/// Paints the source pane, incrementally (§5.2).
///
/// Not driven by the AST: waiting on the debounced parse would make typing feel
/// laggy, so this is a synchronous line-oriented pass on every edit. What makes
/// that affordable is the per-line state cache — an edit re-scans forward only
/// until the recomputed state matches what was already there.
@MainActor
final class SourceHighlighter {
    /// The scanner state each line *begins* in, or nil where it is not known.
    ///
    /// Optional rather than defaulted: a line spliced in by an edit has no
    /// state yet, and a default-valued placeholder is indistinguishable from a
    /// legitimately converged one — so the scan would stop at the first
    /// inserted line and leave the rest of the document stale.
    private var states: [LineScanner.ScanState?] = []
    private var lineStarts: [Int] = []
    private var frontMatterEnd: Int?

    /// Lines past the visible range are settled across later run-loop turns, so
    /// a fence toggled at line 1 of a huge file repaints what the user can see
    /// immediately and finishes quietly (§5.2).
    private var pendingFrom: Int?
    private var settleTask: Task<Void, Never>?

    /// Lines repainted by the most recent synchronous pass. The convergence
    /// rule of §5.2 is only worth having if it actually stops early, and that
    /// is invisible from the outside without this.
    private(set) var linesScannedLastPass = 0

    // MARK: - Entry points

    func rebuild(_ storage: NSTextStorage, visible: NSRange) {
        states = []
        refresh(storage, editedAt: nil, visible: visible, batching: true)
    }

    /// Called from `didProcessEditing`, which is already inside the storage's
    /// own transaction — opening another there is not allowed.
    func edited(_ storage: NSTextStorage, range: NSRange, visible: NSRange) {
        refresh(storage, editedAt: range.location, visible: visible, batching: false)
    }

    // MARK: - The pass

    private func refresh(_ storage: NSTextStorage, editedAt: Int?, visible: NSRange, batching: Bool) {
        settleTask?.cancel()
        let text = storage.string as NSString

        let previousCount = lineStarts.count
        lineStarts = Self.lineStarts(in: text)
        frontMatterEnd = Self.frontMatterClose(text, starts: lineStarts)

        let editedLine = editedAt.map { lineIndex(containing: $0) } ?? 0
        realignStates(previousCount: previousCount, editedLine: editedLine)

        let lastVisible = lineIndex(containing: min(NSMaxRange(visible), max(text.length - 1, 0)))
        scan(from: editedLine, editedLine: editedLine, stopAfter: max(lastVisible, editedLine),
             storage: storage, text: text, batching: batching)
    }

    /// Inserting or deleting lines shifts every cached state after the edit, so
    /// the tail is spliced rather than left misaligned — comparing against a
    /// state that belongs to a different line would stop the scan early and
    /// leave the rest of the document stale.
    private func realignStates(previousCount: Int, editedLine: Int) {
        let delta = lineStarts.count - previousCount
        if states.isEmpty {
            states = Array(repeating: nil, count: lineStarts.count)
            states.indices.first.map { states[$0] = LineScanner.ScanState() }
            return
        }
        if delta > 0 {
            states.insert(contentsOf: Array(repeating: nil, count: delta),
                          at: min(editedLine + 1, states.count))
        } else if delta < 0 {
            let from = min(editedLine + 1, states.count)
            let to = min(from - delta, states.count)
            states.removeSubrange(from..<to)
        }
        if states.count < lineStarts.count {
            states.append(contentsOf: Array(repeating: nil, count: lineStarts.count - states.count))
        } else if states.count > lineStarts.count {
            states.removeSubrange(lineStarts.count..<states.count)
        }
    }

    private func scan(
        from first: Int, editedLine: Int, stopAfter: Int,
        storage: NSTextStorage, text: NSString, batching: Bool
    ) {
        guard !lineStarts.isEmpty, first < lineStarts.count else { return }
        linesScannedLastPass = 0
        if batching { storage.beginEditing() }
        defer { if batching { storage.endEditing() } }

        var carry = states[first] ?? LineScanner.ScanState()
        var line = first

        while line < lineStarts.count {
            states[line] = carry
            let range = lineRange(line, in: text)
            let body = text.substring(with: range)
            let entry = LineScanner.step(&carry, line: body,
                                         insideFrontMatter: frontMatterEnd.map { line < $0 } ?? false)
            paint(body, entry: entry, at: range, in: storage)
            linesScannedLastPass += 1

            let next = line + 1
            guard next < lineStarts.count else { break }

            // Convergence: past the edit, and the carried state matches a
            // *known* cached one, so nothing below can have changed.
            if next > editedLine, let cached = states[next], cached == carry { break }
            states[next] = carry
            line = next

            if line > stopAfter {
                pendingFrom = line
                scheduleSettle(storage)
                break
            }
        }
    }

    private func paint(_ body: String, entry: BlockState, at range: NSRange, in storage: NSTextStorage) {
        storage.setAttributes(Editor.baseAttributes, range: range)
        for token in MarkdownTokenizer.tokens(for: body, state: entry) {
            let absolute = NSRange(location: range.location + token.range.location,
                                   length: token.range.length)
            guard NSMaxRange(absolute) <= NSMaxRange(range) else { continue }
            storage.addAttributes(SourceTheme.attributes(for: token.kind), range: absolute)
        }
    }

    /// Finishes off-screen lines in chunks, yielding between them.
    private func scheduleSettle(_ storage: NSTextStorage) {
        settleTask = Task { [weak self, weak storage] in
            while true {
                await Task.yield()
                guard !Task.isCancelled, let self, let storage,
                      let from = self.pendingFrom else { return }
                let text = storage.string as NSString
                guard from < self.lineStarts.count else { self.pendingFrom = nil; return }
                self.pendingFrom = nil
                self.scan(from: from, editedLine: from - 1,
                          stopAfter: min(from + 500, self.lineStarts.count),
                          storage: storage, text: text, batching: true)
                if self.pendingFrom == nil { return }
            }
        }
    }

    // MARK: - Line geometry

    private func lineRange(_ index: Int, in text: NSString) -> NSRange {
        let start = lineStarts[index]
        let end = index + 1 < lineStarts.count ? lineStarts[index + 1] - 1 : text.length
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

    static func lineStarts(in text: NSString) -> [Int] {
        var starts = [0]
        var cursor = 0
        while cursor < text.length {
            let found = text.range(of: "\n", options: [],
                                   range: NSRange(location: cursor, length: text.length - cursor))
            guard found.location != NSNotFound else { break }
            starts.append(found.location + 1)
            cursor = found.location + 1
        }
        return starts
    }

    /// The line index one past the closing fence, or nil when line 1 does not
    /// open front matter.
    static func frontMatterClose(_ text: NSString, starts: [Int]) -> Int? {
        guard let first = starts.first else { return nil }
        let firstEnd = starts.count > 1 ? starts[1] - 1 : text.length
        guard text.substring(with: NSRange(location: first, length: firstEnd - first)) == "---"
        else { return nil }

        for index in 1..<starts.count {
            let end = index + 1 < starts.count ? starts[index + 1] - 1 : text.length
            let body = text.substring(with: NSRange(location: starts[index], length: end - starts[index]))
            if body == "---" || body == "..." { return index + 1 }
        }
        return nil
    }
}
