import AppKit

/// §8.4, resolved. Global only: the source pane looks the same in every
/// document, so there is no per-document form of any of this (§8.1).
public struct EditorSettings: Equatable, Sendable {
    public var fontChoice: String
    public var size: Double
    public var lineHeight: Double
    public var softWrap: Bool
    public var tabWidth: Double
    public var spellCheck: Bool
    public var smartQuotes: Bool
    public var smartDashes: Bool
    public var textReplacement: Bool
    public var spellingCorrection: Bool
    public var smartInsertDelete: Bool
    public var textCompletion: Bool

    public init(
        fontChoice: String = "System Mono", size: Double = 13, lineHeight: Double = 1.3,
        softWrap: Bool = true, tabWidth: Double = 4, spellCheck: Bool = false,
        smartQuotes: Bool = false, smartDashes: Bool = false, textReplacement: Bool = false,
        spellingCorrection: Bool = false, smartInsertDelete: Bool = false,
        textCompletion: Bool = false
    ) {
        self.fontChoice = fontChoice
        self.size = size
        self.lineHeight = lineHeight
        self.softWrap = softWrap
        self.tabWidth = tabWidth
        self.spellCheck = spellCheck
        self.smartQuotes = smartQuotes
        self.smartDashes = smartDashes
        self.textReplacement = textReplacement
        self.spellingCorrection = spellingCorrection
        self.smartInsertDelete = smartInsertDelete
        self.textCompletion = textCompletion
    }

    /// §5's rule survives every setting here: one family, one size, monospaced.
    /// A proportional face would break the grid the brief asks for, so a
    /// non-monospaced choice falls back to the system monospace.
    @MainActor public var font: NSFont {
        let size = CGFloat(max(6, self.size))
        let family = EditorSettings.family(for: fontChoice)
        if let named = NSFont(name: family, size: size), named.isFixedPitch { return named }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The first concrete family in the curated stack — the editor needs one
    /// `NSFont`, not the CSS fallback chain the preview resolves.
    static func family(for choice: String) -> String {
        switch choice {
        case "Menlo": "Menlo"
        case "System Mono": ".AppleSystemUIFontMonospaced-Regular"
        default: choice
        }
    }
}

extension SettingsStore {
    public var editorSettings: EditorSettings {
        EditorSettings(
            fontChoice: string("editor.font"),
            size: number("editor.size"),
            lineHeight: number("editor.lineHeight"),
            softWrap: flag("editor.softWrap"),
            tabWidth: number("editor.tabWidth"),
            spellCheck: flag("editor.spellCheck"),
            smartQuotes: flag("editor.smartQuotes"),
            smartDashes: flag("editor.smartDashes"),
            textReplacement: flag("editor.textReplacement"),
            spellingCorrection: flag("editor.spellingCorrection"),
            smartInsertDelete: flag("editor.smartInsertDelete"),
            textCompletion: flag("editor.textCompletion")
        )
    }
}
