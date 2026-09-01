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

    /// What the buffer was when these substitutions were computed.
    ///
    /// Every `Substitution` carries an absolute UTF-16 range, held for the whole
    /// walk, and §9.3's watcher goes on firing while the sheet is up: verified
    /// on HEAD 2d34b11, both panes reloaded to unrelated prose with the sheet
    /// still standing on `Before: He said "hello" -- and left.`, and Done then
    /// wrote `Some ent"rely "n–lated prose…` into a document that had never
    /// contained any of it. The reader agreed to changes in a text they were
    /// shown; if that text is gone, so is their agreement.
    public let documentRevision: Int

    /// True once the buffer has moved under the walk (§2.4's revision is the
    /// edit signal).
    public var isStale: Bool { tab.document.revision != documentRevision }

    public init(tab: TabModel, substitutions: [Substitution]) {
        self.tab = tab
        self.pending = substitutions
        self.documentRevision = tab.document.revision
    }

    public var current: Substitution? {
        index < pending.count ? pending[index] : nil
    }
    public var isFinished: Bool { index >= pending.count }
    public var progress: String { "\(min(index + 1, pending.count)) of \(pending.count)" }

    /// Before and after, in enough context to judge (§6.4).
    public func preview(_ substitution: Substitution) -> (before: String, after: String) {
        Self.preview(substitution, in: tab.document.text)
    }

    /// The same, for §6.5's popover, which shows one occurrence with no walk
    /// behind it.
    public static func preview(
        _ substitution: Substitution, in text: String, radius: Int = 32
    ) -> (before: String, after: String) {
        let units = Array(text.utf16)
        let lower = max(0, substitution.range.lowerBound - radius)
        let upper = min(units.count, substitution.range.upperBound + radius)
        guard lower < upper else { return (substitution.original, substitution.replacement) }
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
    ///
    /// Only those. It used to end the walk outright — `index = pending.count` —
    /// and count every *unlike* candidate still ahead of it as `skipped`, so
    /// choosing "Apply All Like This" on the first of 40 quote suggestions
    /// discarded every dash suggestion in the document and reported them as
    /// "skipped as ambiguous" though they were high-confidence and nobody had
    /// been asked. The matches are taken out of the walk and the walk carries
    /// on at the next unlike one.
    public func applyAllLikeThis() {
        guard let current else { return }
        let rule = current.rule
        let context = current.context
        var remaining = Array(pending[..<index])
        for candidate in pending[index...] {
            if candidate.rule == rule && candidate.context == context {
                applied.append(candidate)
            } else {
                remaining.append(candidate)
            }
        }
        // `index` is unchanged and now points at the first unlike candidate.
        pending = remaining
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
    ///
    /// The doc comment used to say this and the code did not do it: the write
    /// was a whole-buffer `replaceText` with no undo registration anywhere
    /// behind it.
    @discardableResult
    public func commit() -> String {
        // The ranges were computed against a buffer that no longer exists.
        // `TypographyActions.apply` would drop them one by one on the content
        // check below it; saying so once is more use than a summary reporting
        // "0 changes" for a walk the reader spent time on.
        guard !isStale else {
            return "This document changed while the review was open, so nothing was applied. Run Fix Typography again to review it as it now stands."
        }
        // The reader chose each of these, so nothing here is "ambiguous".
        guard !applied.isEmpty else {
            return TypographyEngine.summary([], skipped: skipped, skip: .chosen)
        }
        let guarded = StructureGuard.filter(applied, in: tab.document.text)
        TypographyActions.apply(guarded.kept, to: tab, actionName: "Fix Typography")
        return TypographyEngine.summary(guarded.kept, skipped: skipped, skip: .chosen,
                                        blocked: guarded.blocked.count)
    }
}
