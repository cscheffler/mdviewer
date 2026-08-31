import Foundation

/// A net under the classifier, checked before anything is applied.
///
/// §6.1 is right that the AST cannot *classify* context — a smart-quoted link
/// title does not parse as a link, which is the whole reason the repair lexer
/// exists (§3.6, decision-log row 11), and nothing here changes that. But every
/// document-corrupting bug M8's review turned up was a case where the lexer and
/// cmark disagreed and **cmark was right**: `* ---` became `* —` and destroyed
/// the rule inside the list item; `<!-- x -- y -->` became `<!– x – y –>` and
/// destroyed the HTML block. Both are cheap to catch after the fact — re-parse,
/// and look at what happened to the blocks.
///
/// The test is deliberately one-sided. §6.6 says a repair may legitimately
/// *add* structure, and may absorb a paragraph doing it: a smart-quoted
/// reference definition is a paragraph before the repair and no block at all
/// after it. So paragraphs may come and go, and every other block kind is
/// required not to lose an instance.
///
/// **It runs per region, not per document.** Two renders of a 28,000-line file
/// measured 3.0 s, which §6.5's ⌃⌘⏎ — "without leaving the keyboard" — cannot
/// pay. A region is the run of lines between two blank lines that `LineScanner`
/// reports at block state `.none`, so slicing there cannot cut a fence, an HTML
/// block or front matter in half, and only the regions an edit actually lands
/// in are parsed. Fixing one occurrence costs one small region; ⌃⌘T over a
/// whole document still costs the document, which is the honest price of
/// checking all of it.
public enum StructureGuard {
    /// Splits substitutions into the ones that leave the block structure intact
    /// and the ones that do not.
    ///
    /// Two renders per touched region in the common case: one baseline, one for
    /// the batch. Only a region that actually loses a block is bisected, and the
    /// accepted set is re-tested at each step, so what comes back preserves the
    /// structure *together* — not merely one substitution at a time.
    public static func filter(
        _ substitutions: [Substitution], in text: String
    ) -> (kept: [Substitution], blocked: [Substitution]) {
        guard !substitutions.isEmpty else { return ([], []) }
        let units = Array(text.utf16)
        var kept: [Substitution] = []
        var blocked: [Substitution] = []
        for (region, candidates) in group(substitutions, in: text) {
            // Only a region with a dash in it is worth parsing twice.
            //
            // A quote substitution puts a quote where a quote already was —
            // §6.6's premise 2, class-preserving — and no block-level construct
            // in CommonMark is delimited by a quote, so it cannot take a block
            // away; the most it can do is repair one into existence, which §6.6
            // says is allowed and this check permits anyway. A dash delimits
            // thematic breaks, setext underlines, table delimiter rows,
            // front-matter fences, HTML comments and list markers, and every
            // corruption the M8 review found was one. Measured over a
            // 28,000-line document, skipping the quote-only regions took ⌃⌘T
            // from 2.4 s to well under a second.
            guard candidates.contains(where: { $0.rule == .proseDash || $0.rule == .codeDash })
            else { kept += candidates; continue }
            let source = String(decoding: units[region], as: UTF16.self)
            let baseline = counts(of: source)
            var accepted: [Substitution] = []
            keep(candidates[...], in: source, offset: region.lowerBound, baseline: baseline,
                 kept: &accepted, blocked: &blocked)
            kept += accepted
        }
        kept.sort { $0.range.lowerBound < $1.range.lowerBound }
        blocked.sort { $0.range.lowerBound < $1.range.lowerBound }
        return (kept, blocked)
    }

    private static func keep(
        _ candidates: ArraySlice<Substitution>, in source: String, offset: Int,
        baseline: [String: Int], kept: inout [Substitution], blocked: inout [Substitution]
    ) {
        guard !candidates.isEmpty else { return }
        let trial = kept + candidates
        if preserves(baseline, counts(of: applied(trial, to: source, offset: offset))) {
            kept = trial
            return
        }
        guard candidates.count > 1 else {
            blocked.append(candidates[candidates.startIndex])
            return
        }
        let middle = candidates.startIndex + candidates.count / 2
        keep(candidates[..<middle], in: source, offset: offset, baseline: baseline,
             kept: &kept, blocked: &blocked)
        keep(candidates[middle...], in: source, offset: offset, baseline: baseline,
             kept: &kept, blocked: &blocked)
    }

    /// Whether nothing was destroyed: no block kind lost an instance.
    static func preserves(_ before: [String: Int], _ after: [String: Int]) -> Bool {
        for (kind, count) in before where kind != "p" {
            if after[kind, default: 0] < count { return false }
        }
        return true
    }

    // MARK: - Regions

    /// The substitutions that fall in each region, in document order, skipping
    /// every region nothing lands in.
    static func group(
        _ unordered: [Substitution], in text: String
    ) -> [(region: Range<Int>, candidates: [Substitution])] {
        // Sorted here rather than assumed: the confirm walk hands over what the
        // reader accepted in the order they accepted it, and "Apply All Like
        // This" groups by rule, so the list arrives shuffled. The single pass
        // below walks the regions and the substitutions together, and over an
        // unsorted list it silently dropped everything out of order — measured
        // in the running app, a confirm walk that accepted 8 changes committed
        // 5 of them and said so.
        let substitutions = unordered.sorted { $0.range.lowerBound < $1.range.lowerBound }
        let bounds = regions(of: text)
        var grouped: [(Range<Int>, [Substitution])] = []
        var index = 0
        for region in bounds {
            var candidates: [Substitution] = []
            while index < substitutions.count,
                  substitutions[index].range.upperBound <= region.upperBound {
                if substitutions[index].range.lowerBound >= region.lowerBound {
                    candidates.append(substitutions[index])
                }
                index += 1
            }
            if !candidates.isEmpty { grouped.append((region, candidates)) }
        }
        return grouped
    }

    /// Region boundaries, as UTF-16 offset ranges covering the whole document.
    ///
    /// A blank line that `LineScanner` reports at `.none` is outside every
    /// fence, HTML block and front-matter block — the three places where
    /// slicing would change how the text parses. Everything else stays whole.
    static func regions(of text: String) -> [Range<Int>] {
        let lines = RepairLexer.splitLines(text)
        let frontMatterEnd = LineScanner.frontMatterClose(lines.map(\.text))
        var state = LineScanner.ScanState()
        var bounds: [Range<Int>] = []
        var start = 0
        for (index, line) in lines.enumerated() {
            let inFrontMatter = frontMatterEnd.map { index + 1 <= $0 } ?? false
            let entry = LineScanner.step(&state, line: line.text, insideFrontMatter: inFrontMatter)
            let end = line.start + line.units.count
            guard entry == .none, !inFrontMatter, LineScanner.isBlank(line.text) else { continue }
            if end > start { bounds.append(start..<end) }
            start = end
        }
        let total = text.utf16.count
        if total > start || bounds.isEmpty { bounds.append(start..<total) }
        return bounds
    }

    private static func applied(
        _ candidates: [Substitution], to source: String, offset: Int
    ) -> String {
        var units = Array(source.utf16)
        for candidate in candidates.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            let lower = candidate.range.lowerBound - offset
            let upper = candidate.range.upperBound - offset
            guard lower >= 0, upper <= units.count else { continue }
            units.replaceSubrange(lower..<upper, with: Array(candidate.replacement.utf16))
        }
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: - Shape

    /// Block kinds, counted through the whole tree — list items and blockquote
    /// bodies included, because that is where `* ---` hid.
    static func counts(of text: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        tally(MarkdownPipeline.render(text).tree, into: &counts)
        return counts
    }

    private static func tally(_ blocks: [Block], into counts: inout [String: Int]) {
        for block in blocks {
            switch block {
            case .heading(let level, _, _):
                counts["h\(level)", default: 0] += 1
            case .paragraph:
                counts["p", default: 0] += 1
            case .codeBlock:
                counts["code", default: 0] += 1
            case .list(let ordered, _, _, let items, _):
                counts["list(\(ordered))", default: 0] += 1
                for item in items { tally(item.blocks, into: &counts) }
            case .table(_, _, let rows, _):
                counts["table", default: 0] += 1
                counts["tr", default: 0] += rows.count
            case .blockQuote(let children, _):
                counts["quote", default: 0] += 1
                tally(children, into: &counts)
            case .callout(let kind, _, _, let children, _):
                counts["callout(\(kind.rawValue))", default: 0] += 1
                tally(children, into: &counts)
            case .thematicBreak:
                counts["hr", default: 0] += 1
            case .htmlBlock:
                counts["html", default: 0] += 1
            case .mathDisplay:
                counts["math", default: 0] += 1
            case .footnoteDefinition(_, _, let children, _):
                counts["note", default: 0] += 1
                tally(children, into: &counts)
            }
        }
    }
}
