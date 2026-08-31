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
    /// §11: Increase Contrast is honoured here rather than by a second
    /// palette. The setting is read *inside* the dynamic provider, so it
    /// re-resolves when the reader changes it with no redraw hook of ours in
    /// the path — the same property that already makes light and dark work.
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let base = isDark ? dark : light
            guard shouldHeighten() else { return base }
            return heighten(base, onDark: isDark)
        }
    }

    /// The Increase Contrast flag, behind a hook rather than read inline.
    ///
    /// `heighten` was covered; the *call site* was not. Deleting this guard
    /// left the whole suite green and `heighten` dead code, because the only
    /// way to reach the branch was to turn the setting on for the whole
    /// machine — which a test must not do. Read through a closure, a test can
    /// pin it (see `AppearanceTests.increaseContrastReachesThePalette`) and the
    /// app keeps reading the real flag *inside* the provider, so it still
    /// re-resolves when the reader changes it with no redraw hook in the path.
    static var shouldHeighten: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    /// Pushes a token colour away from the background it sits on. The hue is
    /// left where it is: these hues carry meaning in §5.1, and rotating them
    /// would make "heading blue" and "link blue" harder to tell apart, which is
    /// the opposite of the point.
    static func heighten(_ colour: NSColor, onDark: Bool) -> NSColor {
        guard let srgb = colour.usingColorSpace(.sRGB) else { return colour }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        srgb.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        // Saturation moves *with* brightness, not against it. Raising both on a
        // dark background measurably lowered contrast — heading blue went from
        // 8.62:1 to 7.76:1 — because a more saturated colour is a darker one,
        // and the background it had to escape was already dark.
        return NSColor(
            hue: hue,
            saturation: onDark ? saturation * 0.75 : min(1, saturation * 1.15),
            brightness: onDark ? min(1, brightness + (1 - brightness) * 0.5)
                               : max(0, brightness * 0.55),
            alpha: alpha)
    }

    static let heading    = dynamic(light: #colorLiteral(red: 0.05, green: 0.28, blue: 0.63, alpha: 1), dark: #colorLiteral(red: 0.53, green: 0.75, blue: 1.00, alpha: 1))
    /// Not `tertiaryLabelColor`: composited over `textBackgroundColor` that
    /// measured 1.88:1 in light and 2.26:1 in dark, and this colour carries
    /// heading hashes, emphasis markers, fence markers, table pipes, delimiter
    /// rows and link URLs — content, not chrome, so §11's 3:1 floor applies.
    static let marker     = dynamic(light: #colorLiteral(red: 0.50, green: 0.50, blue: 0.53, alpha: 1), dark: #colorLiteral(red: 0.58, green: 0.58, blue: 0.61, alpha: 1))
    static let code       = dynamic(light: #colorLiteral(red: 0.65, green: 0.20, blue: 0.13, alpha: 1), dark: #colorLiteral(red: 0.95, green: 0.62, blue: 0.51, alpha: 1))
    static let codeBack   = dynamic(light: NSColor.black.withAlphaComponent(0.045),
                                    dark: NSColor.white.withAlphaComponent(0.07))
    static let link       = dynamic(light: #colorLiteral(red: 0.12, green: 0.36, blue: 0.75, alpha: 1), dark: #colorLiteral(red: 0.47, green: 0.71, blue: 1.00, alpha: 1))
    static let wiki       = dynamic(light: #colorLiteral(red: 0.44, green: 0.22, blue: 0.70, alpha: 1), dark: #colorLiteral(red: 0.78, green: 0.62, blue: 1.00, alpha: 1))
    static let list       = dynamic(light: #colorLiteral(red: 0.72, green: 0.38, blue: 0.03, alpha: 1), dark: #colorLiteral(red: 0.96, green: 0.71, blue: 0.35, alpha: 1))
    static let quote      = dynamic(light: #colorLiteral(red: 0.24, green: 0.44, blue: 0.30, alpha: 1), dark: #colorLiteral(red: 0.56, green: 0.81, blue: 0.63, alpha: 1))
    static let maths      = dynamic(light: #colorLiteral(red: 0.08, green: 0.45, blue: 0.47, alpha: 1), dark: #colorLiteral(red: 0.44, green: 0.85, blue: 0.86, alpha: 1))
    static let footnote   = dynamic(light: #colorLiteral(red: 0.51, green: 0.26, blue: 0.55, alpha: 1), dark: #colorLiteral(red: 0.85, green: 0.66, blue: 0.90, alpha: 1))
    /// §6.5's live typography mark. Deliberately outside §5.1's palette: it
    /// says "the tool would change this", not "this is a heading".
    static let typographyMark = dynamic(
        light: NSColor(srgbRed: 0.75, green: 0.35, blue: 0.05, alpha: 1),
        dark: NSColor(srgbRed: 1.00, green: 0.70, blue: 0.35, alpha: 1))

    static let metadata   = NSColor.secondaryLabelColor
    /// A checked box reads as done rather than as one more list marker (§5.1).
    static let taskDone   = dynamic(light: #colorLiteral(red: 0.06, green: 0.44, blue: 0.27, alpha: 1), dark: #colorLiteral(red: 0.40, green: 0.85, blue: 0.62, alpha: 1))
    static let hardBreak  = dynamic(light: #colorLiteral(red: 0.72, green: 0.38, blue: 0.03, alpha: 1).withAlphaComponent(0.25),
                                    dark: #colorLiteral(red: 0.96, green: 0.71, blue: 0.35, alpha: 1).withAlphaComponent(0.3))

    /// The five callout accents, shared with the preview: `base.css` names the
    /// same ten values through `light-dark()`, so the two panes cannot disagree
    /// about what "warning" looks like (§11).
    ///
    /// Warning and tip were darkened on the light side at the M9 review. Both
    /// cleared this pane's own 3:1 floor (§5.1) but not WCAG's 4.5:1 for the
    /// preview's callout titles, which are 16px/600 — below the large-text
    /// threshold. Measured over each callout's 7%-tinted background:
    /// warning 3.81 → 4.84, tip 4.43 → 4.89.
    static func accent(_ kind: CalloutKind) -> NSColor {
        switch kind {
        case .note:      dynamic(light: #colorLiteral(red: 0.13, green: 0.36, blue: 0.78, alpha: 1), dark: #colorLiteral(red: 0.50, green: 0.71, blue: 1.00, alpha: 1))
        case .tip:       dynamic(light: #colorLiteral(red: 0.055, green: 0.478, blue: 0.290, alpha: 1), dark: #colorLiteral(red: 0.40, green: 0.85, blue: 0.62, alpha: 1))
        case .important: dynamic(light: #colorLiteral(red: 0.44, green: 0.22, blue: 0.70, alpha: 1), dark: #colorLiteral(red: 0.78, green: 0.62, blue: 1.00, alpha: 1))
        case .warning:   dynamic(light: #colorLiteral(red: 0.561, green: 0.388, blue: 0.00, alpha: 1), dark: #colorLiteral(red: 0.95, green: 0.76, blue: 0.30, alpha: 1))
        case .caution:   dynamic(light: #colorLiteral(red: 0.71, green: 0.09, blue: 0.15, alpha: 1), dark: #colorLiteral(red: 1.00, green: 0.55, blue: 0.55, alpha: 1))
        }
    }

    /// Derived once per font, not once per token: `NSFontManager.convert` is
    /// not cheap, and the highlighter asks for these on every token of every
    /// line it paints (§12). `fontDidChange` is the only thing that rebuilds
    /// them, so §8.4's size and family reach the pane without giving that back.
    private(set) static var bold = Self.derivedBold()
    private(set) static var italic = Self.derivedItalic()
    private(set) static var boldItalic = NSFontManager.shared.convert(
        Self.derivedBold(), toHaveTrait: .italicFontMask)

    private static func derivedBold() -> NSFont {
        NSFont.monospacedSystemFont(ofSize: Editor.baseFont.pointSize, weight: .bold)
    }
    private static func derivedItalic() -> NSFont {
        NSFontManager.shared.convert(Editor.baseFont, toHaveTrait: .italicFontMask)
    }

    /// Called by `Editor.baseFont`'s observer. The token cache holds the *old*
    /// faces, so it has to go with them — a stale cache is how a size change
    /// leaves every bold span at the previous size.
    static func fontDidChange() {
        bold = derivedBold()
        italic = derivedItalic()
        boldItalic = NSFontManager.shared.convert(bold, toHaveTrait: .italicFontMask)
        cache.removeAll()
    }

    private static var cache: [TokenKind: [NSAttributedString.Key: Any]] = [:]

    /// Attributes layered over `Editor.baseAttributes`. Returning only what
    /// differs is what lets the highlighter reset a line to base and then add,
    /// without ever naming a colour for "no token here".
    ///
    /// Memoised: the dictionaries hold semantic and dynamic colours, which
    /// re-resolve per appearance when they are *drawn*, so caching them cannot
    /// pin the pane to one appearance (§11).
    static func attributes(for kind: TokenKind) -> [NSAttributedString.Key: Any] {
        if let cached = cache[kind] { return cached }
        let built = build(kind)
        cache[kind] = built
        return built
    }

    private static func build(_ kind: TokenKind) -> [NSAttributedString.Key: Any] {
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
        case .taskBox(let checked):
                              return [.foregroundColor: checked ? taskDone : list, .font: bold]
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
