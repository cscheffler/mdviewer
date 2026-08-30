import AppKit

/// Colours for the source pane (§5.1).
///
/// **One font, one size.** The brief is explicit that the right pane stays a
/// monospace grid, so nothing here changes size or family — distinction comes
/// only from colour, weight, italic, underline and strikethrough. Every colour
/// is appearance-aware, so switching between light and dark re-resolves it with
/// no redraw hook of ours in the path (§11).
@MainActor
enum SourceTheme {
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    static let heading    = dynamic(light: #colorLiteral(red: 0.05, green: 0.28, blue: 0.63, alpha: 1), dark: #colorLiteral(red: 0.53, green: 0.75, blue: 1.00, alpha: 1))
    static let marker     = NSColor.tertiaryLabelColor
    static let code       = dynamic(light: #colorLiteral(red: 0.65, green: 0.20, blue: 0.13, alpha: 1), dark: #colorLiteral(red: 0.95, green: 0.62, blue: 0.51, alpha: 1))
    static let codeBack   = dynamic(light: NSColor.black.withAlphaComponent(0.045),
                                    dark: NSColor.white.withAlphaComponent(0.07))
    static let link       = dynamic(light: #colorLiteral(red: 0.12, green: 0.36, blue: 0.75, alpha: 1), dark: #colorLiteral(red: 0.47, green: 0.71, blue: 1.00, alpha: 1))
    static let wiki       = dynamic(light: #colorLiteral(red: 0.44, green: 0.22, blue: 0.70, alpha: 1), dark: #colorLiteral(red: 0.78, green: 0.62, blue: 1.00, alpha: 1))
    static let list       = dynamic(light: #colorLiteral(red: 0.72, green: 0.38, blue: 0.03, alpha: 1), dark: #colorLiteral(red: 0.96, green: 0.71, blue: 0.35, alpha: 1))
    static let quote      = dynamic(light: #colorLiteral(red: 0.24, green: 0.44, blue: 0.30, alpha: 1), dark: #colorLiteral(red: 0.56, green: 0.81, blue: 0.63, alpha: 1))
    static let maths      = dynamic(light: #colorLiteral(red: 0.08, green: 0.45, blue: 0.47, alpha: 1), dark: #colorLiteral(red: 0.44, green: 0.85, blue: 0.86, alpha: 1))
    static let footnote   = dynamic(light: #colorLiteral(red: 0.51, green: 0.26, blue: 0.55, alpha: 1), dark: #colorLiteral(red: 0.85, green: 0.66, blue: 0.90, alpha: 1))
    static let metadata   = NSColor.secondaryLabelColor
    static let hardBreak  = dynamic(light: #colorLiteral(red: 0.72, green: 0.38, blue: 0.03, alpha: 1).withAlphaComponent(0.25),
                                    dark: #colorLiteral(red: 0.96, green: 0.71, blue: 0.35, alpha: 1).withAlphaComponent(0.3))

    static func accent(_ kind: CalloutKind) -> NSColor {
        switch kind {
        case .note:      dynamic(light: #colorLiteral(red: 0.13, green: 0.36, blue: 0.78, alpha: 1), dark: #colorLiteral(red: 0.50, green: 0.71, blue: 1.00, alpha: 1))
        case .tip:       dynamic(light: #colorLiteral(red: 0.06, green: 0.51, blue: 0.31, alpha: 1), dark: #colorLiteral(red: 0.40, green: 0.85, blue: 0.62, alpha: 1))
        case .important: dynamic(light: #colorLiteral(red: 0.44, green: 0.22, blue: 0.70, alpha: 1), dark: #colorLiteral(red: 0.78, green: 0.62, blue: 1.00, alpha: 1))
        case .warning:   dynamic(light: #colorLiteral(red: 0.65, green: 0.45, blue: 0.02, alpha: 1), dark: #colorLiteral(red: 0.95, green: 0.76, blue: 0.30, alpha: 1))
        case .caution:   dynamic(light: #colorLiteral(red: 0.71, green: 0.09, blue: 0.15, alpha: 1), dark: #colorLiteral(red: 1.00, green: 0.55, blue: 0.55, alpha: 1))
        }
    }

    /// Attributes layered over `Editor.baseAttributes`. Returning only what
    /// differs is what lets the highlighter reset a line to base and then add,
    /// without ever naming a colour for "no token here".
    static func attributes(for kind: TokenKind) -> [NSAttributedString.Key: Any] {
        let bold = NSFont.monospacedSystemFont(ofSize: Editor.baseFont.pointSize, weight: .bold)
        let italic = NSFontManager.shared.convert(Editor.baseFont, toHaveTrait: .italicFontMask)
        let boldItalic = NSFontManager.shared.convert(bold, toHaveTrait: .italicFontMask)

        switch kind {
        case .heading:        return [.foregroundColor: heading, .font: bold]
        case .headingMarker:  return [.foregroundColor: marker, .font: bold]
        case .emphasisMarker: return [.foregroundColor: marker]
        case .strong:         return [.font: bold]
        case .emphasis:       return [.font: italic]
        case .strongEmphasis: return [.font: boldItalic]
        case .strikethrough:  return [.strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                      .strikethroughColor: NSColor.secondaryLabelColor]
        case .inlineCode:     return [.foregroundColor: code, .backgroundColor: codeBack]
        case .fenceMarker:    return [.foregroundColor: marker, .backgroundColor: codeBack]
        case .fenceInfo:      return [.foregroundColor: maths, .backgroundColor: codeBack]
        case .codeBody:       return [.foregroundColor: code, .backgroundColor: codeBack]
        case .linkMarker:     return [.foregroundColor: marker]
        case .linkLabel:      return [.foregroundColor: link]
        case .linkURL:        return [.foregroundColor: marker, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                      .underlineColor: marker]
        case .wikiMarker:     return [.foregroundColor: marker]
        case .wikiLink:       return [.foregroundColor: wiki]
        case .listMarker:     return [.foregroundColor: list, .font: bold]
        case .taskBox:        return [.foregroundColor: list]
        case .quoteMarker:    return [.foregroundColor: quote, .font: bold]
        case .callout(let k): return [.foregroundColor: accent(k), .font: bold]
        case .tableStructure: return [.foregroundColor: marker]
        case .mathDelimiter:  return [.foregroundColor: marker]
        case .math:           return [.foregroundColor: maths]
        case .footnote:       return [.foregroundColor: footnote]
        case .frontMatter:    return [.foregroundColor: metadata]
        // Trailing spaces are invisible; a background is the only way to see them.
        case .hardBreak:      return [.backgroundColor: hardBreak]
        }
    }
}
