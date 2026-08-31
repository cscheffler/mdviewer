import AppKit
import Testing
@testable import AppCore

/// §11's appearance and accessibility promises.
@MainActor
@Suite("Appearance and accessibility (§11)")
struct AppearanceTests {
    /// Contrast against the background the token is drawn on, composited —
    /// a semi-transparent colour measures 21:1 unflattened and means nothing.
    private func contrast(_ colour: NSColor, on background: NSColor) -> Double {
        func luminance(_ raw: NSColor) -> Double {
            let flat = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
                .blended(withFraction: 1, of: raw) ?? raw
            guard let c = flat.usingColorSpace(.sRGB) else { return 0 }
            func channel(_ v: CGFloat) -> Double {
                let v = Double(v)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(c.redComponent)
                 + 0.7152 * channel(c.greenComponent)
                 + 0.0722 * channel(c.blueComponent)
        }
        let a = luminance(colour), b = luminance(background)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// §11: Increase Contrast is honoured. Asserted as a property of the
    /// transform rather than by flipping a system-wide setting on the machine
    /// running the tests.
    @Test("Raising contrast moves every token away from its background")
    func heightenIncreasesContrast() {
        let onLight = NSColor.white
        let onDark = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        // The §5.1 palette, resolved for each appearance.
        let samples: [(String, NSColor, NSColor)] = [
            ("heading", NSColor(srgbRed: 0.05, green: 0.28, blue: 0.63, alpha: 1),
                        NSColor(srgbRed: 0.53, green: 0.75, blue: 1.00, alpha: 1)),
            ("link", NSColor(srgbRed: 0.12, green: 0.36, blue: 0.75, alpha: 1),
                     NSColor(srgbRed: 0.47, green: 0.71, blue: 1.00, alpha: 1)),
            ("code", NSColor(srgbRed: 0.65, green: 0.20, blue: 0.13, alpha: 1),
                     NSColor(srgbRed: 0.95, green: 0.62, blue: 0.51, alpha: 1)),
            ("quote", NSColor(srgbRed: 0.24, green: 0.44, blue: 0.30, alpha: 1),
                      NSColor(srgbRed: 0.56, green: 0.81, blue: 0.63, alpha: 1)),
        ]
        for (name, light, dark) in samples {
            let plainLight = contrast(light, on: onLight)
            let raisedLight = contrast(SourceTheme.heighten(light, onDark: false), on: onLight)
            #expect(raisedLight > plainLight, "\(name) got no darker on a light background")

            let plainDark = contrast(dark, on: onDark)
            let raisedDark = contrast(SourceTheme.heighten(dark, onDark: true), on: onDark)
            #expect(raisedDark > plainDark, "\(name) got no lighter on a dark background")
        }
    }

    /// Raising contrast must not collapse two tokens onto the same colour —
    /// §5.1's distinctions are the whole point of the palette.
    @Test("Raised colours stay distinguishable from each other")
    func heightenKeepsHues() {
        let heading = SourceTheme.heighten(
            NSColor(srgbRed: 0.05, green: 0.28, blue: 0.63, alpha: 1), onDark: false)
        let link = SourceTheme.heighten(
            NSColor(srgbRed: 0.12, green: 0.36, blue: 0.75, alpha: 1), onDark: false)
        #expect(heading != link)
    }

    /// §11: the preview follows the setting too, and the stylesheet is where
    /// that lives.
    @Test("The preview stylesheet answers prefers-contrast")
    func previewContrast() throws {
        let root = try #require(Bundle.module.resourceURL)
        let css = try String(contentsOf: root.appendingPathComponent("preview/base.css"),
                             encoding: .utf8)
        #expect(css.contains("@media (prefers-contrast: more)"))
        // …and Reduce Motion, which the callout marker's transition needs.
        #expect(css.contains("@media (prefers-reduced-motion: reduce)"))
    }

    /// §11: nothing in the preview scrolls the document sideways. Each of the
    /// three wide things gets its own scroll box, and prose breaks instead.
    @Test("Wide content scrolls in its own box, never the page")
    func nothingScrollsThePage() throws {
        let root = try #require(Bundle.module.resourceURL)
        let css = try String(contentsOf: root.appendingPathComponent("preview/base.css"),
                             encoding: .utf8)
        #expect(css.contains("overflow-wrap: break-word"), "prose must break, not scroll")
        // Every block for the selector, not just the first: `.math-display` is
        // declared twice, and the first one carries only its font.
        for selector in ["pre {", "table {", ".math-display {"] {
            var rest = Substring(css)
            var scrolls = false
            while let start = rest.range(of: selector) {
                let block = rest[start.upperBound...].prefix(while: { $0 != "}" })
                if block.contains("overflow-x") { scrolls = true; break }
                rest = rest[start.upperBound...]
            }
            #expect(scrolls, "\(selector) has no scroll box of its own")
        }
    }
}
