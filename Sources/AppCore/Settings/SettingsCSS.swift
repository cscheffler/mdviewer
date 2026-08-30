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
        // "Hover" and "never" both mean no underline at rest, so the resting
        // value alone cannot tell the hover rule which of them is in force.
        if case .choice(let c)? = values["links.underline"] {
            out["--link-underline-hover"] = (c == "never") ? "none" : "underline"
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
            return switch c {
            case "letter": "lower-alpha"
            case "symbol": "symbols(cyclic \"*\" \"†\" \"‡\" \"§\")"
            default: "decimal"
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
