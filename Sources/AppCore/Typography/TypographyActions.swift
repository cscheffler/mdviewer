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

    static func remember(_ ignores: [IgnoredSubstitution], for tab: TabModel, in settings: SettingsStore) {
        guard !ignores.isEmpty else { return }
        // An untitled document has no record until first save (§9.6), so its
        // ignores wait on the tab and are folded in when the record appears.
        guard let id = tab.recordID, let records = settings.persistence?.records,
              var record = records.record(id: id)
        else {
            tab.pendingIgnores.append(contentsOf: ignores)
            return
        }
        record.ignoredSubstitutions.append(contentsOf: ignores)
        records.upsert(record)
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
        let text = TypographyEngine.apply(automatic, to: tab.document.text)
        if text != tab.document.text { tab.document.replaceText(text, markingDirty: true) }
        workspace.notify("Typography fixed", TypographyEngine.summary(
            automatic, skipped: candidates.count - automatic.count))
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
        tab.document.replaceText(
            TypographyEngine.apply([hit], to: tab.document.text), markingDirty: true)
        tab.selectedRange = NSRange(location: hit.range.lowerBound, length: 0)
        return true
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
        tab.selectedRange = NSRange(location: target.range.lowerBound,
                                    length: target.range.count)
        return true
    }
}
