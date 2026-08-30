import Foundation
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

    /// A local image as a `data:` URI. Remote images are left alone by default
    /// (§10) — inlining them silently would turn an export into a network
    /// fetch the reader never asked for.
    static func dataURI(for url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        return "data:\(type);base64,\(data.base64EncodedString())"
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
