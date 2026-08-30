import AppKit

/// The source pane's find bar (§5), as menu actions.
///
/// `NSTextView.usesFindBar` puts the bar in the scroll view but gives nothing
/// a way to open it: SwiftUI contributes no Find menu of its own, so ⌘F had no
/// key equivalent and nothing ever sent `performTextFinderAction:`. §5 relies
/// on find to navigate a 10,000-line document.
///
/// The actions travel the responder chain rather than reaching for an editor,
/// so they land on whichever text view is first responder — and are inert,
/// rather than wrong, when none is (§9.3).
/// `@MainActor` because both members touch AppKit: `NSMenuItem` and `NSApp` are
/// main-actor isolated, and without it Swift 6 warns at every call. The warning
/// only appears on a clean rebuild, so it went unnoticed while `make build`
/// reported success from a warm `.build`.
@MainActor
enum FindCommands {
    /// `performTextFinderAction:` reads which action it is out of the sender's
    /// `tag`; that is the whole protocol.
    static func sender(for action: NSTextFinder.Action) -> NSMenuItem {
        let item = NSMenuItem()
        item.tag = action.rawValue
        return item
    }

    static func perform(_ action: NSTextFinder.Action) {
        NSApp.sendAction(
            #selector(NSResponder.performTextFinderAction(_:)),
            to: nil,
            from: sender(for: action)
        )
    }
}
