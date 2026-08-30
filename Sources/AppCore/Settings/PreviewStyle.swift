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
            syntaxTheme: values["code.theme"]?.string ?? "auto"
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
}
