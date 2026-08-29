import AppKit

/// The one window (§9.3). Everything that must become visible — a
/// Finder-opened file, ⌘N with the window closed, a save prompt — goes through
/// here rather than each caller poking at `NSApp`.
///
/// The scene installs `raise`, because only it can reopen a `Window` scene the
/// user has closed. It stays nil in tests, where there is no `NSApp` to touch.
@MainActor
public enum MainWindow {
    public static var raise: (@MainActor () -> Void)?

    static func present() { raise?() }

    /// Host for a sheet. Nil before the window exists, in which case prompts
    /// run application-modal instead.
    static var sheetHost: NSWindow? {
        guard NSApp != nil else { return nil }
        return NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible }
    }
}
