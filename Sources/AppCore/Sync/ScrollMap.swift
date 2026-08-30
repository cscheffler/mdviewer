import Foundation

/// One block's position in the preview: the source lines it came from, where it
/// sits, and how tall it is (§7.1).
///
/// The extent matters as much as the position. A block's rendered height is
/// what the fraction *inside* it scales over; mapping that fraction onto the
/// line gap to the next block instead makes a paragraph written on one source
/// line — the normal style for anyone who does not hard-wrap — squeeze its
/// whole rendered height into one line of travel, so the follower stalls and
/// then lurches.
public struct Anchor: Equatable, Sendable, Codable {
    /// First source line of the block, 1-indexed: the same origin as
    /// `data-src-line` (§3.4) and as everything else crossing the bridge.
    public let line: Int
    /// Last source line of the block, inclusive.
    public let end: Int
    /// Top of the block, in the pane's own scroll coordinates.
    public let top: Double
    /// The block's rendered height.
    public let height: Double

    public init(line: Int, end: Int, top: Double, height: Double) {
        self.line = line
        self.end = end
        self.top = top
        self.height = height
    }

    /// A block occupying a single source line — an editor fragment, or a test
    /// map that does not care about extents.
    public init(line: Int, top: Double, height: Double) {
        self.init(line: line, end: line, top: top, height: height)
    }

    /// `end` defaults to `line` so a map that predates the attribute — or a
    /// nested element the renderer emitted without one — still decodes.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        line = try values.decode(Int.self, forKey: .line)
        end = try values.decodeIfPresent(Int.self, forKey: .end) ?? line
        top = try values.decode(Double.self, forKey: .top)
        height = try values.decode(Double.self, forKey: .height)
    }
}

/// Maps between a *fractional* source line and a pixel offset (§7.2).
///
/// Fractional because snapping block to block would make the follower jump: a
/// long paragraph would hold the follower still and then lurch. Inside a block
/// the fraction runs over the block's own `[top, top + height]`; between blocks
/// it runs over the gap, which is the whitespace the source spends its blank
/// lines on. The two rules meet at a shared point, so the map is one continuous
/// piecewise-linear function rather than two.
///
/// Built once and queried many times: §12 puts this on the scroll path, and
/// rebuilding per event is what §7.1 is at pains to avoid.
///
/// The mirror of this lives in `bridge.js`, which interpolates for the
/// editor-driven direction to save a round trip per frame (§7.2). §13 asserts
/// the two agree — which is only worth anything because this is the map the
/// editor pane itself runs on.
public struct ScrollMap: Equatable, Sendable {
    /// A point where the line→pixel slope changes: a block's first line at its
    /// top, and the first line *past* it at its bottom.
    struct Knot: Equatable, Sendable {
        var line: Double
        var offset: Double
    }

    private let knots: [Knot]

    public var isEmpty: Bool { knots.isEmpty }

    public init(_ anchors: [Anchor]) {
        var candidates: [Knot] = []
        candidates.reserveCapacity(anchors.count * 2)
        for anchor in anchors {
            candidates.append(Knot(line: Double(anchor.line), offset: anchor.top))
            // The first line *past* the block, at the block's bottom edge. This
            // is what makes the fraction inside a block scale by the block's own
            // extent, and — for the last anchor — it is the terminal knot,
            // without which everything below the last block's top is unmapped
            // and the final block breaks in both directions.
            candidates.append(
                Knot(line: Double(max(anchor.end, anchor.line) + 1),
                     offset: anchor.top + max(0, anchor.height))
            )
        }
        candidates.sort { $0.line == $1.line ? $0.offset < $1.offset : $0.line < $1.line }

        // Nested blocks repeat and overlap their parent's span (§7.1), so the
        // sequence has to be filtered into a monotone one rather than trusted:
        // a list's closing knot sits past every one of its items. Strictly
        // increasing in line, non-decreasing in offset. Where two blocks share
        // a line the lower one wins — that is the next sibling's top rather
        // than the previous sibling's bottom, which is the reading position a
        // reader would recognise.
        var kept: [Knot] = []
        kept.reserveCapacity(candidates.count)
        for candidate in candidates {
            guard let last = kept.last else { kept.append(candidate); continue }
            if candidate.line == last.line {
                if candidate.offset >= last.offset { kept[kept.count - 1] = candidate }
            } else if candidate.offset >= last.offset {
                kept.append(candidate)
            }
        }
        knots = kept
    }

    /// Where the given fractional line sits.
    public func offset(forLine line: Double) -> Double? {
        guard let first = knots.first, let last = knots.last else { return nil }
        if line <= first.line { return first.offset }
        if line >= last.line { return last.offset }

        let index = span { $0.line <= line }
        let lower = knots[index]
        let upper = knots[index + 1]
        let width = upper.line - lower.line
        guard width > 0 else { return lower.offset }
        return lower.offset + (line - lower.line) / width * (upper.offset - lower.offset)
    }

    /// Which fractional line sits at the given offset.
    public func line(atOffset offset: Double) -> Double? {
        guard let first = knots.first, let last = knots.last else { return nil }
        if offset <= first.offset { return first.line }
        if offset >= last.offset { return last.line }

        let index = span { $0.offset <= offset }
        let lower = knots[index]
        let upper = knots[index + 1]
        let height = upper.offset - lower.offset
        guard height > 0 else { return lower.line }
        return lower.line + (offset - lower.offset) / height * (upper.line - lower.line)
    }

    /// Index of the last knot satisfying `predicate`, which is monotone over
    /// the array — so the answer is the span containing the query.
    private func span(where predicate: (Knot) -> Bool) -> Int {
        var low = 0
        var high = knots.count - 2
        while low < high {
            let mid = (low + high + 1) / 2
            if predicate(knots[mid]) { low = mid } else { high = mid - 1 }
        }
        return low
    }
}
