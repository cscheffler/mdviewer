import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The bundled files §10 inlines, and the rewriting each needs on the way in.
enum ExportAssets {
    static func resource(_ path: String) -> String? {
        guard let root = Bundle.module.resourceURL?.absoluteURL else { return nil }
        return try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    static func resourceData(_ path: String) -> Data? {
        guard let root = Bundle.module.resourceURL?.absoluteURL else { return nil }
        return try? Data(contentsOf: root.appendingPathComponent(path))
    }

    /// KaTeX's stylesheet with its fonts turned into `data:` URIs.
    ///
    /// Only WOFF2 ships, but the stylesheet also names `.woff` and `.ttf` for
    /// older browsers. Those files are not there, so leaving the references in
    /// an exported document would have the reader's browser reach for files
    /// that do not exist beside it — §10 promises a file that opens with no
    /// network and no sidecar. Every `src` is therefore rebuilt from the one
    /// format actually present.
    static func katexCSS() -> String? {
        guard let css = resource("katex/katex.min.css") else { return nil }
        return rewriteFontSources(in: css, directory: "katex/fonts")
    }

    /// Rewrites each `src:` list down to the WOFF2 that exists, embedded.
    static func rewriteFontSources(in css: String, directory: String) -> String {
        var out = ""
        var rest = Substring(css)
        while let range = rest.range(of: "url(") {
            out += rest[..<range.lowerBound]
            let afterOpen = range.upperBound
            guard let close = rest[afterOpen...].firstIndex(of: ")") else {
                out += rest[range.lowerBound...]
                return out
            }
            let reference = rest[afterOpen..<close]
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            let name = (reference as NSString).lastPathComponent
            if name.hasSuffix(".woff2"),
               let data = resourceData("\(directory)/\(name)") {
                out += "url(data:font/woff2;base64,\(data.base64EncodedString()))"
            } else {
                // A format we do not ship. Emitting nothing here would leave a
                // stray comma in the `src` list, so a harmless self-reference
                // keeps the declaration well-formed and the WOFF2 above it wins.
                out += "url(data:font/woff2;base64,)"
            }
            rest = rest[rest.index(after: close)...]
        }
        return out + rest
    }

    /// An image on its way into an export: the `data:` URI that carries its
    /// bytes, and whether those bytes are actually an image.
    struct Embedded {
        var uri: String
        /// False when the bytes are there but nothing can draw them. §4.1's
        /// marker then travels with the export, because the reader's browser
        /// will fail on the same bytes and a broken image with no explanation
        /// is worse than one with.
        var decodable: Bool
    }

    /// An image as a `data:` URI, with a verdict on its bytes. Called for a
    /// local file always, and for a remote one only when the reader asked for
    /// it: §10 leaves remote images as URLs by default, because inlining them
    /// silently would turn an export into a network fetch nobody asked for.
    ///
    /// **Decodability is decided here, not in the page.** The offscreen render
    /// marks an image it could not load from an async `error` event, and the
    /// export deliberately does not wait for the page's image loads
    /// (`Exporter.export`), so that event has not fired when the DOM is
    /// snapshotted: a genuinely corrupt file used to export unmarked. Swift is
    /// already holding the bytes one line above, so it answers the question
    /// itself and the answer no longer depends on a race.
    static func embed(_ url: URL) -> Embedded? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        return Embedded(uri: "data:\(type);base64,\(data.base64EncodedString())",
                        decodable: decodes(data, type: type))
    }

    /// Whether ImageIO can make sense of these bytes.
    ///
    /// The check is the *properties* of frame 0, not a full decode: a corrupt
    /// file yields an empty dictionary, while a whole-image decode of a large
    /// photograph would cost far more than the read did. SVG is exempt —
    /// ImageIO does not read it at all and would call every valid SVG broken,
    /// while WebKit renders one from a `data:` URI perfectly well.
    private static func decodes(_ data: Data, type: String) -> Bool {
        if type == "image/svg+xml" { return true }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any]
        else { return false }
        return properties[kCGImagePropertyPixelWidth] != nil
    }

    /// §10's highlight theme, matching the resolved page appearance. Under
    /// `auto` both ship behind their media queries, exactly as the preview
    /// serves them.
    static func highlightCSS(theme: String) -> String {
        let light = resource("highlight/github-light.css") ?? ""
        let dark = resource("highlight/github-dark.css") ?? ""
        switch theme {
        case "github": return light
        case "github-dark": return dark
        default:
            return """
            @media (prefers-color-scheme: light) {\n\(light)\n}
            @media (prefers-color-scheme: dark) {\n\(dark)\n}
            """
        }
    }
}
