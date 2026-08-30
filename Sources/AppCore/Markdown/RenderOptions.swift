import Foundation

/// The settings that change the *emitted HTML* rather than a CSS property —
/// §8.3's ⚙ five, minus the two the page can handle on its own (the syntax
/// theme swaps a stylesheet, and footnote placement moves existing nodes).
///
/// These are the reason §4.2 has a structural path at all: everything else in
/// §8.3 reaches the page as a custom property with no re-render, but changing
/// one of these means the markup itself is different, so the document has to be
/// rendered again and morphed in.
public struct RenderOptions: Sendable, Equatable {
    /// §8.3 Page → Front Matter: `hidden` drops it, `metadata` shows the keys.
    public var showFrontMatter: Bool
    /// §8.3 Code → Line Numbers. Only marks the `<pre>`; the gutter itself is
    /// built in the page, because highlight.js rewrites `code`'s innerHTML and
    /// would destroy anything emitted inside it.
    public var lineNumbers: Bool
    /// §8.3 Images → Caption from Alt Text.
    public var imageCaptions: Bool
    /// §8.3 Callouts → Collapsed by Default. `open` is an attribute, so this
    /// is markup rather than styling — CSS cannot open a `<details>`.
    public var calloutsCollapsed: Bool

    public init(
        showFrontMatter: Bool = false,
        lineNumbers: Bool = false,
        imageCaptions: Bool = false,
        calloutsCollapsed: Bool = false
    ) {
        self.showFrontMatter = showFrontMatter
        self.lineNumbers = lineNumbers
        self.imageCaptions = imageCaptions
        self.calloutsCollapsed = calloutsCollapsed
    }
}
