import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves the preview's assets over `mdviewer://` (§4.1).
///
/// Two hosts:
///   `mdviewer://app/…` — files from the bundle: KaTeX, highlight.js, the CSS
///                        and the bridge, plus the generated shell itself.
///   `mdviewer://doc/…` — files relative to the current document's directory.
///
/// This avoids temp files, keeps ~600 KB of KaTeX out of every render, and lets
/// KaTeX's stylesheet resolve its own font URLs, which are relative and cannot
/// resolve under `loadHTMLString(baseURL: nil)`.
@MainActor
final class PreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "mdviewer"
    static let shellURL = URL(string: "\(scheme)://app/index.html")!

    /// The document's directory, or nil for an untitled document (§9.6), in
    /// which case `doc` requests fail closed rather than resolving somewhere
    /// arbitrary.
    var documentDirectory: URL?

    private let shell: () -> String
    private var live = Set<ObjectIdentifier>()

    init(shell: @escaping () -> String) {
        self.shell = shell
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let token = ObjectIdentifier(task)
        live.insert(token)

        guard let url = task.request.url else { return finish(task, token: token, error: .badURL) }

        if url.host == "app", url.path == "/index.html" {
            return respond(task, token: token, data: Data(shell().utf8), mime: "text/html")
        }
        guard let file = resolve(url) else {
            return finish(task, token: token, error: .fileDoesNotExist)
        }
        guard let data = try? Data(contentsOf: file) else {
            return finish(task, token: token, error: .fileDoesNotExist)
        }
        respond(task, token: token, data: data, mime: Self.mime(for: file))
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        // Messaging a stopped task raises; forget it instead.
        live.remove(ObjectIdentifier(task))
    }

    // MARK: - Resolution

    private func resolve(_ url: URL) -> URL? {
        let relative = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        guard !relative.isEmpty else { return nil }

        // `Bundle.module.resourceURL` already points at the bundle's Resources
        // directory, and is a *relative* URL — so it must not have "Resources"
        // appended, and `.path` would drop its base without `.absoluteURL`.
        let root: URL?
        switch url.host {
        case "app": root = Bundle.module.resourceURL?.absoluteURL
        case "doc": root = documentDirectory?.absoluteURL
        default: root = nil
        }
        guard let root else { return nil }

        // Containment: a document-relative path must not escape upward.
        let base = root.standardizedFileURL
        let candidate = base.appendingPathComponent(relative).standardizedFileURL
        guard candidate.path.hasPrefix(base.path) else { return nil }
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    static func mime(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
    }

    // MARK: - Replying

    private func respond(_ task: any WKURLSchemeTask, token: ObjectIdentifier, data: Data, mime: String) {
        guard live.contains(token), let url = task.request.url else { return }
        let response = URLResponse(
            url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: "utf-8"
        )
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
        live.remove(token)
    }

    private func finish(_ task: any WKURLSchemeTask, token: ObjectIdentifier, error: URLError.Code) {
        guard live.contains(token) else { return }
        task.didFailWithError(URLError(error))
        live.remove(token)
    }
}
