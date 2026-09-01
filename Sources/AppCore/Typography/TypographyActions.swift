import AppKit
import Foundation

/// §6.4's command, and §6.5's per-occurrence fixes.
@MainActor
public enum TypographyActions {
    /// Everything the tool would change in this document, with the reader's
    /// rules and the document's own ignore list applied.
    public static func substitutions(
        for tab: TabModel, settings: SettingsStore, scope: Range<Int>? = nil
    ) -> [Substitution] {
        TypographyEngine.substitutions(
            in: tab.document.text,
            rules: settings.typographyRules,
            ignores: ignores(for: tab, in: settings),
            scope: scope
        )
    }

    /// §6.5's list lives in the §9.1 record, so it survives a relaunch.
    public static func ignores(for tab: TabModel, in settings: SettingsStore) -> [IgnoredSubstitution] {
        guard let id = tab.recordID, let records = settings.persistence?.records else {
            return tab.pendingIgnores
        }
        return (records.record(id: id)?.ignoredSubstitutions ?? []) + tab.pendingIgnores
    }

    /// Writes new ignores where they will survive a relaunch (§9.1).
    ///
    /// A record exists only for a document that has been saved *and* has
    /// something to record (§9.2's step 3), so an ordinary file that has never
    /// overridden a setting has none — the common case, not just §9.6's
    /// untitled one. The ignores went onto `tab.pendingIgnores`, which nothing
    /// ever folded into a record, and were lost at quit. So the record is
    /// claimed here, exactly as a first override claims one; only a document
    /// with no path at all still has to wait, and `Persistence.didSave` folds
    /// its list in at first save.
    static func remember(_ ignores: [IgnoredSubstitution], for tab: TabModel, in settings: SettingsStore) {
        guard !ignores.isEmpty else { return }
        guard let records = settings.persistence?.records, let url = tab.document.url else {
            tab.pendingIgnores.append(contentsOf: ignores)
            return
        }
        var record = tab.recordID.flatMap { records.record(id: $0) }
            ?? records.claim(
                url: url, text: Persistence.onDiskText(for: tab, at: url),
                overrides: tab.settingOverrides,
                preferring: tab.recordID,
                // The buffer may hold unsaved work; §9.2 refreshes a
                // fingerprint on open and on save, and this is neither — and a
                // record *created* here would otherwise be fingerprinted
                // against text that has never been on disk.
                refreshingFingerprint: false
            )
        tab.recordID = record.id
        record.ignoredSubstitutions.append(contentsOf: ignores)
        records.upsert(record)
    }

    // MARK: - Applying (§6.4)

    /// Applies substitutions as **one undoable action**, and leaves the caret
    /// where the reader had it.
    ///
    /// Every path used to go through `Document.replaceText`, a whole-buffer
    /// swap: no undo, and the caret at the end of the document.
    @discardableResult
    static func apply(
        _ substitutions: [Substitution], to tab: TabModel,
        actionName: String, selecting: NSRange? = nil
    ) -> Bool {
        let substitutions = current(substitutions, in: tab.document.text)
        guard !substitutions.isEmpty else { return false }
        let edits = substitutions.map {
            TextEdit(range: NSRange(location: $0.range.lowerBound, length: $0.range.count),
                     replacement: $0.replacement)
        }
        let before = tab.selectedRange
        let after = selecting ?? shifted(before, by: substitutions)
        let done = tab.document.applyEdits(edits, actionName: actionName,
                                           selecting: after, wasSelecting: before)
        if done { tab.selectedRange = after }
        return done
    }

    /// Drops any substitution whose range no longer holds the character it was
    /// computed from.
    ///
    /// A `Substitution` is an absolute UTF-16 range plus the text that was
    /// there, and everything that produces one — the confirm walk (§6.4), the
    /// popover, ⌃⌘⏎ — can be separated from the buffer it measured by §9.3's
    /// silent reload. `Document.perform` bounds-checks but cannot content-check:
    /// it is handed `TextEdit`s, which carry no record of what they expected to
    /// replace. So the check belongs here, where `original` still exists.
    /// Verified: without it, a reload under an open confirm sheet committed
    /// three "changes" into text that had never contained the characters they
    /// were computed from.
    static func current(_ substitutions: [Substitution], in text: String) -> [Substitution] {
        guard !substitutions.isEmpty else { return [] }
        let units = text as NSString
        return substitutions.filter { substitution in
            let range = NSRange(location: substitution.range.lowerBound,
                                length: substitution.range.count)
            guard range.location >= 0, NSMaxRange(range) <= units.length else { return false }
            return units.substring(with: range) == substitution.original
        }
    }

    /// Where a selection ends up once the edits under and before it change
    /// length. `--` → `–` shrinks by one, so a caret past it moves.
    static func shifted(_ selection: NSRange, by substitutions: [Substitution]) -> NSRange {
        var location = selection.location
        var length = selection.length
        for substitution in substitutions {
            let delta = (substitution.replacement as NSString).length - substitution.range.count
            if substitution.range.upperBound <= selection.location {
                location += delta
            } else if substitution.range.lowerBound < selection.location + selection.length {
                length += delta
            }
        }
        return NSRange(location: max(0, location), length: max(0, length))
    }

    // MARK: - §6.4 The command

    /// Format ▸ Fix Typography… Scope is the whole document, or the selection
    /// when one exists.
    public static func fixTypography(
        _ tab: TabModel, settings: SettingsStore, in workspace: Workspace,
        scope: Range<Int>? = nil
    ) {
        let candidates = substitutions(for: tab, settings: settings, scope: scope)
        guard !candidates.isEmpty else {
            workspace.notify("Nothing to fix",
                             "The typography here already looks right.")
            return
        }
        if settings.confirmsEachSubstitution {
            workspace.typographySession = TypographySession(tab: tab, substitutions: candidates)
            return
        }
        // Automatic mode applies high-confidence substitutions whose rule is
        // set to auto; everything else is reported as skipped rather than
        // silently dropped (§6.3, §6.4).
        let rules = settings.typographyRules
        let automatic = candidates.filter {
            $0.confidence == .high && rules.action(for: $0.rule) == .auto
        }
        let guarded = StructureGuard.filter(automatic, in: tab.document.text)
        apply(guarded.kept, to: tab, actionName: "Fix Typography")
        workspace.notify("Typography fixed", TypographyEngine.summary(
            guarded.kept, skipped: candidates.count - automatic.count,
            blocked: guarded.blocked.count))
    }

    /// §6.5's ⌃⌘⏎: apply the suggestion at the caret without leaving the
    /// keyboard.
    @discardableResult
    public static func fixAtCaret(
        _ tab: TabModel, settings: SettingsStore
    ) -> Bool {
        let caret = tab.selectedRange.location
        let candidates = substitutions(for: tab, settings: settings)
        guard let hit = candidates.first(where: {
            $0.range.contains(caret) || $0.range.lowerBound == caret
        }) ?? candidates.first(where: { $0.range.upperBound == caret }) else { return false }
        return fix(hit, in: tab, settings: settings)
    }

    /// One suggestion, from ⌃⌘⏎ or from §6.5's popover.
    @discardableResult
    public static func fix(
        _ substitution: Substitution, in tab: TabModel, settings: SettingsStore
    ) -> Bool {
        guard StructureGuard.filter([substitution], in: tab.document.text).blocked.isEmpty
        else { return false }
        // The caret lands *after* the character it replaced, which is where a
        // reader who just fixed something expects to carry on typing; it used
        // to land in front of it, so ⌃⌘⏎ twice re-proposed the same occurrence.
        let landing = NSRange(
            location: substitution.range.lowerBound + (substitution.replacement as NSString).length,
            length: 0)
        return apply([substitution], to: tab, actionName: "Fix Suggestion", selecting: landing)
    }

    /// §6.5's Ignore, from the popover or the confirm walk.
    public static func ignore(
        _ substitution: Substitution, in tab: TabModel, settings: SettingsStore
    ) {
        let units = Array(tab.document.text.utf16)
        remember([IgnoreKey.make(rule: substitution.rule, character: substitution.original,
                                 in: units, at: substitution.range.lowerBound)],
                 for: tab, in: settings)
    }

    /// §6.5's ⌃⌘] and ⌃⌘[.
    @discardableResult
    public static func moveToSuggestion(
        _ tab: TabModel, settings: SettingsStore, forward: Bool
    ) -> Bool {
        let caret = tab.selectedRange.location
        let candidates = substitutions(for: tab, settings: settings)
        let target = forward
            ? candidates.first { $0.range.lowerBound > caret }
                ?? candidates.first
            : candidates.last { $0.range.lowerBound < caret }
                ?? candidates.last
        guard let target else { return false }
        let range = NSRange(location: target.range.lowerBound, length: target.range.count)
        tab.selectedRange = range
        // The model value alone moved nothing: the text view is the only thing
        // that owns a caret, and until this call §6.5's two keystrokes were
        // silent no-ops.
        tab.document.editorHooks.select(range)
        return true
    }

    /// The suggestion covering a character offset, for §6.5's popover.
    public static func suggestion(
        at offset: Int, in tab: TabModel, settings: SettingsStore
    ) -> Substitution? {
        let candidates = substitutions(for: tab, settings: settings)
        return candidates.first { $0.range.contains(offset) }
            ?? candidates.first { $0.range.lowerBound == offset }
    }
}
