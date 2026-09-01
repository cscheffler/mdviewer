import AppKit

/// The one window (§9.3). Everything that must become visible — a
/// Finder-opened file, ⌘N with the window closed, a save prompt — goes through
/// here rather than each caller poking at `NSApp`.
///
/// The scene installs `raise`, because only it can reopen a `Window` scene the
/// user has closed. It stays nil in tests, where there is no `NSApp` to touch.
@MainActor
public enum MainWindow {
    /// The window the app opens at. Declared here rather than at the
    /// `.defaultSize` call site so §3.5's degradation threshold can be checked
    /// against it: `footnotes.marginMinimum` shipped at 660 while a 50/50
    /// split of this width gives a preview pane of about 549, so margin
    /// footnotes — the feature BRIEF.md describes in most detail — silently
    /// never engaged out of the box, and no test could see it because the
    /// number lived in the executable target where `AppCore`'s tests cannot
    /// reach.
    public static let defaultSize = CGSize(width: 1100, height: 720)

    /// What the preview gets at that size, once the split and the scroller are
    /// taken out. `HSplitView` divides the content evenly; the divider is 1 pt
    /// and the overlay scroller reserves none until it shows.
    public static var defaultPaneWidth: CGFloat { (defaultSize.width - 1) / 2 }

    public static var raise: (@MainActor () -> Void)?

    static func present() { raise?() }

    /// Host for a sheet. Nil before the window exists, in which case prompts
    /// run application-modal instead.
    static var sheetHost: NSWindow? {
        guard NSApp != nil else { return nil }
        return NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible }
    }
}
