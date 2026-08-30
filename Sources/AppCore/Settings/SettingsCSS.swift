import Foundation

/// Turns resolved settings into CSS custom properties (§8.3, §4.3).
///
/// Two conventions carry most of the work.
///
/// A boolean is never emitted as `true`/`0`/`1`: CSS cannot branch on those
/// without style container queries, so each flag resolves to *the value its
/// property actually takes* when on and when off. `Underline` becomes
/// `underline` or `none`, and the stylesheet says `text-decoration:
/// var(--link-underline)` with no conditional anywhere.
///
/// An empty colour emits **nothing**. The stylesheet reads every colour as
/// `var(--link-colour, <fallback>)`, so an unset colour falls through to the
/// appearance-driven default and keeps working in both light and dark. Writing
/// an explicit empty string instead would produce an invalid declaration, and
/// writing a resolved light-mode colour would freeze the page in light mode.
public enum SettingsCSS {
    /// `--name: value` pairs, ready for `style.setProperty` or a `:root` block.
    public static func variables(from values: [String: SettingValue]) -> [String: String] {
        var out: [String: String] = [:]
        for definition in SettingsCatalogue.all {
            guard case .variable(let name, let unit) = definition.effect,
                  let value = values[definition.key],
                  let rendered = render(value, name: name, unit: unit, key: definition.key)
            else { continue }
            out["--" + name] = rendered
        }
        derive(&out, from: values)
        return out
    }

    /// A few settings drive two properties that cannot share one value.
    private static func derive(_ out: inout [String: String], from values: [String: SettingValue]) {
        // One appearance for the whole page (§11). With the theme on Automatic
        // an explicitly chosen page colour still settles it, so `color-scheme` —
        // and with it the canvas, `CanvasText` and every unset colour — resolves
        // against the same value the syntax stylesheet is chosen by.
        switch resolvedTheme(from: values) {
        case "light": out["--theme"] = "light"
        case "dark": out["--theme"] = "dark"
        default: break              // `page.theme` already emitted `light dark`
        }
        // "Hover" and "never" both mean no underline at rest, so the resting
        // value alone cannot tell the hover rule which of them is in force.
        if case .choice(let c)? = values["links.underline"] {
            out["--link-underline-hover"] = (c == "never") ? "none" : "underline"
        }
        // Section numbering nests: h3 and h4 need their own `content`, and one
        // flag cannot be three property values.
        if case .flag(true)? = values["headings.numbering"] {
            out["--heading-numbering-3"] = "counter(h2) \".\" counter(h3) \". \""
            out["--heading-numbering-4"] =
                "counter(h2) \".\" counter(h3) \".\" counter(h4) \". \""
        } else {
            out["--heading-numbering-3"] = "\"\""
            out["--heading-numbering-4"] = "\"\""
        }
        // The header underline's "follow" case has to reproduce the *bottom*
        // component of the border-width shorthand, and `1px 0` is not something
        // a `border-bottom-width` can be given. So the bottom is derived here,
        // where the borders choice is in hand.
        if case .choice(let borders)? = values["tables.borders"] {
            out["--table-borders-bottom"] =
                borders == "none" ? "0" : "var(--table-border-width, 1px)"
        }
        // A square checkbox is not one property but four, and CSS has no way to
        // apply a *block* of rules conditionally — so the choice is spread over
        // properties whose absent state falls back to the platform control.
        if case .choice("square")? = values["lists.checkbox"] {
            out["--task-checkbox"] = "none"
            out["--task-checkbox-size"] = "0.95em"
            out["--task-checkbox-border"] =
                "1.5px solid color-mix(in srgb, currentColor 45%, transparent)"
            out["--task-checkbox-tick"] = "\"\\2713\""
        }
    }

    /// The one appearance everything resolves against (§11): `light`, `dark`,
    /// or `auto` for "follow the system".
    ///
    /// It is not just `page.theme`. `color-scheme` decides what the canvas,
    /// `CanvasText` and every unset colour resolve to, but `prefers-color-scheme`
    /// — which selects the syntax stylesheet — reads the *system* appearance, so
    /// the two could disagree and did: forcing the page light on a dark Mac left
    /// GitHub Dark's #c9d1d9 on the light code surface at about 1.35:1.
    ///
    /// An explicitly chosen page background is itself a statement of
    /// appearance, and the pair is one pair rather than one per theme: setting
    /// only Background to white on a dark Mac left white text on it. Rather
    /// than freeze a second colour the reader did not choose, the background's
    /// own lightness decides which appearance the page is in, which is what
    /// `color-scheme` then resolves the *text* colour against.
    public static func resolvedTheme(from values: [String: SettingValue]) -> String {
        if case .choice(let theme)? = values["page.theme"], theme == "light" || theme == "dark" {
            return theme
        }
        if case .colour(let hex)? = values["page.background"], let light = lightness(of: hex) {
            return light < 0.5 ? "dark" : "light"
        }
        if case .colour(let hex)? = values["page.foreground"], let light = lightness(of: hex) {
            return light < 0.5 ? "light" : "dark"
        }
        return "auto"
    }

    /// Relative luminance, near enough: the decision is light-or-dark, not a
    /// contrast ratio, so the sRGB transfer function is not worth the arithmetic.
    private static func lightness(of hex: String) -> Double? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("#") else { return nil }
        text.removeFirst()
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// Which highlight.js stylesheet the page should apply, given that
    /// `prefers-color-scheme` cannot see a forced page theme (§11).
    /// `auto` means "leave it to the media queries", and is only reachable when
    /// the page itself is following the system.
    public static func syntaxSheet(from values: [String: SettingValue]) -> String {
        let chosen = values["code.theme"]?.string ?? "auto"
        guard chosen == "auto" else { return chosen }
        return switch resolvedTheme(from: values) {
        case "light": "github"
        case "dark": "github-dark"
        default: "auto"
        }
    }

    /// The `:root` block for the self-contained export (§6).
    public static func rootBlock(from values: [String: SettingValue]) -> String {
        let vars = variables(from: values)
        let body = vars.keys.sorted().map { "  \($0): \(vars[$0]!);" }.joined(separator: "\n")
        return ":root {\n\(body)\n}"
    }

    private static func render(
        _ value: SettingValue, name: String, unit: String, key: String
    ) -> String? {
        switch value {
        case .colour(let hex):
            // Unset: leave the property absent so the stylesheet's fallback wins.
            let trimmed = hex.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        case .number(let n):
            return format(n) + unit
        case .text(let s):
            return string(s, name: name)
        case .choice(let c):
            return choice(c, name: name, key: key)
        case .flag(let on):
            return flag(on, name: name)
        }
    }

    static func format(_ n: Double) -> String {
        n == n.rounded() && abs(n) < 1e15
            ? String(Int(n))
            : String(format: "%g", n)
    }

    private static func string(_ s: String, name: String) -> String {
        switch name {
        // A `content` string has to arrive quoted, and a user-typed quote
        // would otherwise terminate the declaration early.
        case "footnote-heading":
            let text = s.isEmpty ? "Footnotes" : s
            return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\")
                             .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        default:
            return s
        }
    }

    private static func choice(_ c: String, name: String, key: String) -> String? {
        switch name {
        case "body-font", "mono-font":
            return SettingsCatalogue.stack(for: c)
        case "heading-font":
            // "Inherit" means the body's stack, not the keyword: `font-family:
            // inherit` on an h2 inside a blockquote would inherit the quote's.
            return c == "Inherit" ? "var(--body-font)" : SettingsCatalogue.stack(for: c)
        case "theme":
            return switch c {
            case "light": "light"
            case "dark": "dark"
            default: "light dark"
            }
        case "text-align":
            return c            // left | justify are already the CSS values
        case "code-wrap":
            return c == "wrap" ? "pre-wrap" : "pre"
        case "table-overflow":
            return c == "wrap" ? "visible" : "auto"
        case "table-borders":
            // A `border-width` shorthand, so the three cases need no rule of
            // their own: "0" kills all four sides, "<w> 0" keeps top and
            // bottom only, "<w>" draws the grid.
            return switch c {
            case "none": "0"
            case "horizontal": "var(--table-border-width, 1px) 0"
            default: "var(--table-border-width, 1px)"
            }
        case "link-underline":
            return switch c {
            case "always": "underline"
            case "never": "none"
            default: "none"     // hover: the :hover rule turns it back on
            }
        case "image-align":
            return c == "center" ? "auto" : "0"      // a margin-inline value
        case "math-align":
            return c            // center | left
        case "task-checkbox":
            // Must be a real `appearance` keyword. A custom property that
            // substitutes to an unknown value is "invalid at computed-value
            // time", which resets the property to its *initial* value rather
            // than ignoring the declaration — and `appearance`'s initial value
            // is `none`, so emitting the bare choice erased the checkbox.
            return c == "square" ? "none" : "auto"
        case "footnote-marker":
            // `symbols()` is not implemented in WebKit and, being invalid at
            // computed-value time, reset `list-style-type` to `disc` rather
            // than being ignored — the same trap as `task-checkbox` above.
            // base.css declares the counter style this names.
            return switch c {
            case "letter": "lower-alpha"
            case "symbol": "mdv-footnote-symbols"
            default: "decimal"
            }
        case "list-marker-style":
            // "auto" emits *nothing*, so base.css's per-level fallbacks keep
            // the browser's disc / circle / square nesting. Any other choice is
            // already the CSS keyword.
            return c == "auto" ? nil : c
        case "table-header-underline":
            return switch c {
            case "none": "0"
            case "thin": "1px"
            case "medium": "2px"
            case "thick": "3px"
            default: "var(--table-borders-bottom, var(--table-border-width, 1px))"
            }
        case "rule-style":
            return c            // solid | dashed | dotted
        default:
            return c
        }
    }

    /// Each flag resolves to the value its property takes, on and off.
    private static func flag(_ on: Bool, name: String) -> String? {
        switch name {
        case "hyphens":                return on ? "auto" : "manual"
        case "heading-numbering":      return on ? "counter(h2) \". \"" : "\"\""
        case "quote-style":            return on ? "italic" : "normal"
        case "table-zebra":            return on ? "var(--table-zebra-colour, var(--sunken))"
                                                 : "transparent"
        case "callout-icon":           return on ? "inline-block" : "none"
        case "link-external":          return on ? "\"\\2197\"" : "\"\""
        case "image-shadow":           return on ? "0 2px 10px rgb(0 0 0 / 0.18)" : "none"
        case "footnote-separator":     return on ? "1px" : "0"
        case "footnote-backlinks":     return on ? "inline" : "none"
        case "math-numbering":         return on ? "block" : "none"
        default:                       return on ? "block" : "none"
        }
    }
}
