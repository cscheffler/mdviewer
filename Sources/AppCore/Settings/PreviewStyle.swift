import Foundation

/// Everything the preview page needs from the settings, resolved for one
/// document — the CSS custom properties plus the two page-level settings that
/// are not properties.
///
/// `Equatable`, and that is the point: the pane pushes across the bridge only
/// what actually changed, so dragging a slider does not re-send eighty
/// unchanged properties on every frame.
public struct PreviewStyle: Equatable, Sendable {
    public var variables: [String: String]
    public var footnoteMode: String
    /// The highlight.js stylesheet to apply — already resolved against the
    /// page theme (§11), so `auto` here means the page itself is following the
    /// system and the media queries are the right answer.
    public var syntaxTheme: String

    public init(
        variables: [String: String] = [:],
        footnoteMode: String = FootnotePlacement.endOfDocument.rawValue,
        syntaxTheme: String = "auto"
    ) {
        self.variables = variables
        self.footnoteMode = footnoteMode
        self.syntaxTheme = syntaxTheme
    }
}

extension SettingsStore {
    /// The §8.3 settings as the preview consumes them.
    public func previewStyle(for tab: TabModel?) -> PreviewStyle {
        let values = effectiveValues(for: tab)
        return PreviewStyle(
            variables: SettingsCSS.variables(from: values),
            footnoteMode: values["footnotes.placement"]?.string
                ?? FootnotePlacement.endOfDocument.rawValue,
            // Resolved, not the raw choice: the stylesheet the page picks for
            // `auto` is chosen by `prefers-color-scheme`, which reports the
            // *system* appearance and cannot see a forced page theme. Both
            // halves of the page's appearance are decided here so they cannot
            // disagree (§11).
            syntaxTheme: SettingsCSS.syntaxSheet(from: values)
        )
    }

    /// The subset of §8.3 that changes the markup rather than its styling.
    public func renderOptions(for tab: TabModel?) -> RenderOptions {
        RenderOptions(
            showFrontMatter: string("page.frontMatter", for: tab) == "metadata",
            lineNumbers: flag("code.lineNumbers", for: tab),
            imageCaptions: flag("images.caption", for: tab),
            calloutsCollapsed: flag("callouts.collapsed", for: tab)
        )
    }

    /// Everything a `TabModel` caches from the settings, resolved for one
    /// document.
    ///
    /// These live on the tab rather than being read where they are used because
    /// one editor and one web view serve every tab: the panes are rebound, not
    /// rebuilt, across a switch (§4.2), so neither can read a value from a view
    /// that exists only while its document is on screen. That makes pushing
    /// them someone's job — and it has to be somewhere that sees *every* tab.
    public struct TabSettings: Equatable, Sendable {
        public var renderOptions: RenderOptions
        public var syncScroll: Bool
        public var renderDebounce: Duration
    }

    public func tabSettings(for tab: TabModel?) -> TabSettings {
        TabSettings(
            renderOptions: renderOptions(for: tab),
            syncScroll: flag("app.syncScroll", for: tab),
            renderDebounce: .milliseconds(Int(max(0, number("app.debounce", for: tab))))
        )
    }

    /// One value that moves when any open tab's resolved settings move —
    /// including when a tab is opened, which is the case a per-document view
    /// cannot see at all.
    public func tabSettings(for tabs: [TabModel]) -> [TabSettings] {
        tabs.map { tabSettings(for: $0) }
    }

    /// §8.5 and §4.3, for every open document rather than the frontmost one.
    /// Reproduced before this existed: turn Line Numbers on, switch tabs, and
    /// the second tab still renders without a gutter — its `onChange` observed
    /// a global that had not moved since the view was built, so it never fired.
    public func pushSettings(to tabs: [TabModel]) {
        for tab in tabs {
            let resolved = tabSettings(for: tab)
            tab.renderOptions = resolved.renderOptions
            tab.sync.isEnabled = resolved.syncScroll
            tab.renderDebounce = resolved.renderDebounce
        }
    }
}
