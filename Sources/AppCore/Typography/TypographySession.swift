import Foundation
import Observation

/// §6.4's confirm mode, as a model: a walk through the substitutions with the
/// four choices the sheet offers.
@MainActor
@Observable
public final class TypographySession: Identifiable {
    public let id = UUID()

    public let tab: TabModel
    public private(set) var pending: [Substitution]
    public private(set) var index = 0
    public private(set) var applied: [Substitution] = []
    public private(set) var skipped = 0

    /// New ignores raised during this walk, to be written to the §9.1 record.
    public private(set) var newIgnores: [IgnoredSubstitution] = []

    public init(tab: TabModel, substitutions: [Substitution]) {
        self.tab = tab
        self.pending = substitutions
    }

    public var current: Substitution? {
        index < pending.count ? pending[index] : nil
    }
    public var isFinished: Bool { index >= pending.count }
    public var progress: String { "\(min(index + 1, pending.count)) of \(pending.count)" }

    /// Before and after, in enough context to judge (§6.4).
    public func preview(_ substitution: Substitution) -> (before: String, after: String) {
        let units = Array(tab.document.text.utf16)
        let lower = max(0, substitution.range.lowerBound - 32)
        let upper = min(units.count, substitution.range.upperBound + 32)
        let before = String(decoding: units[lower..<upper], as: UTF16.self)
        var patched = Array(units[lower..<upper])
        let offset = substitution.range.lowerBound - lower
        patched.replaceSubrange(
            offset..<(offset + substitution.range.count),
            with: Array(substitution.replacement.utf16))
        return (before, String(decoding: patched, as: UTF16.self))
    }

    // MARK: - The four choices

    public func apply() {
        guard let current else { return }
        applied.append(current)
        index += 1
    }

    public func skip() {
        guard current != nil else { return }
        skipped += 1
        index += 1
    }

    /// Everything sharing this substitution's rule *and* context type (§6.4).
    public func applyAllLikeThis() {
        guard let current else { return }
        let rule = current.rule
        let context = current.context
        var cursor = index
        while cursor < pending.count {
            if pending[cursor].rule == rule && pending[cursor].context == context {
                applied.append(pending[cursor])
            }
            cursor += 1
        }
        // Everything from here on has been decided one way or the other.
        skipped += pending[index...].count { $0.rule != rule || $0.context != context }
        index = pending.count
    }

    /// §6.5's ignore: keyed by content, so it survives the edits this very walk
    /// is about to make.
    public func ignoreInThisDocument() {
        guard let current else { return }
        let units = Array(tab.document.text.utf16)
        newIgnores.append(IgnoreKey.make(
            rule: current.rule, character: current.original,
            in: units, at: current.range.lowerBound))
        index += 1
    }

    /// Writes the accepted changes as one undoable action (§6.4).
    @discardableResult
    public func commit() -> String {
        guard !applied.isEmpty else { return TypographyEngine.summary([], skipped: skipped) }
        let text = TypographyEngine.apply(applied, to: tab.document.text)
        tab.document.replaceText(text, markingDirty: true)
        return TypographyEngine.summary(applied, skipped: skipped)
    }
}

private extension Array {
    func count(where predicate: (Element) -> Bool) -> Int {
        reduce(into: 0) { total, element in if predicate(element) { total += 1 } }
    }
}

private extension ArraySlice {
    func count(_ predicate: (Element) -> Bool) -> Int {
        reduce(into: 0) { total, element in if predicate(element) { total += 1 } }
    }
}
