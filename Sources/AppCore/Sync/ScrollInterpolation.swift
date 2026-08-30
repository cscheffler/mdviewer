import Foundation

/// One block's position in the preview: the source line it came from, where it
/// sits, and how tall it is (§7.1).
public struct Anchor: Equatable, Sendable, Codable {
    public let line: Int
    public let top: Double
    public let height: Double

    public init(line: Int, top: Double, height: Double) {
        self.line = line
        self.top = top
        self.height = height
    }
}

/// Maps between a *fractional* source line and a pixel offset (§7.2).
///
/// Fractional because snapping block to block would make the follower jump: a
/// long paragraph would hold the follower still and then lurch. The fraction is
/// progress between one anchor's line and the next's, so both directions move
/// continuously.
///
/// Pure functions over a plain array, so §13 can test the mathematics without a
/// web view — including the empty and single-anchor cases, which is where a
/// binary search usually goes wrong.
public enum ScrollInterpolation {
    /// Where the given fractional line sits.
    public static func offset(forLine line: Double, in anchors: [Anchor]) -> Double? {
        guard let first = anchors.first, let last = anchors.last else { return nil }
        if anchors.count == 1 || line <= Double(first.line) { return first.top }
        if line >= Double(last.line) { return last.top }

        let index = span(containing: line, in: anchors)
        let lower = anchors[index]
        let upper = anchors[index + 1]
        let width = Double(upper.line - lower.line)
        guard width > 0 else { return lower.top }
        let progress = (line - Double(lower.line)) / width
        return lower.top + progress * (upper.top - lower.top)
    }

    /// Which fractional line sits at the given offset.
    public static func line(atOffset offset: Double, in anchors: [Anchor]) -> Double? {
        guard let first = anchors.first, let last = anchors.last else { return nil }
        if anchors.count == 1 || offset <= first.top { return Double(first.line) }
        if offset >= last.top { return Double(last.line) }

        let index = spanTop(containing: offset, in: anchors)
        let lower = anchors[index]
        let upper = anchors[index + 1]
        let height = upper.top - lower.top
        guard height > 0 else { return Double(lower.line) }
        let progress = (offset - lower.top) / height
        return Double(lower.line) + progress * Double(upper.line - lower.line)
    }

    /// Index of the anchor starting the span that contains `line`.
    private static func span(containing line: Double, in anchors: [Anchor]) -> Int {
        var low = 0
        var high = anchors.count - 2
        while low < high {
            let mid = (low + high + 1) / 2
            if Double(anchors[mid].line) <= line { low = mid } else { high = mid - 1 }
        }
        return low
    }

    private static func spanTop(containing offset: Double, in anchors: [Anchor]) -> Int {
        var low = 0
        var high = anchors.count - 2
        while low < high {
            let mid = (low + high + 1) / 2
            if anchors[mid].top <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }
}
