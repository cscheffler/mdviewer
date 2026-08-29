import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves the preview's assets over `mdviewer://` (§4.1).
///
/// Three hosts:
///   `mdviewer://app/…`  — files from the bundle: KaTeX, highlight.js, the CSS
///                         and the bridge, plus the generated shell itself.
///   `mdviewer://doc/…`  — files relative to the current document's directory.
///   `mdviewer://file/…` — an absolute path the document named itself.
///
/// This avoids temp files, keeps ~600 KB of KaTeX out of every render, and lets
/// KaTeX's stylesheet resolve its own font URLs, which are relative and cannot
/// resolve under `loadHTMLString(baseURL: nil)`.
@MainActor
final class PreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    /// `nonisolated` because §3.4's renderer writes it into every rewritten
    /// destination, and that runs off the main actor (§3.6).
    nonisolated static let scheme = "mdviewer"
    static let shellURL = URL(string: "\(scheme)://app/index.html")!

    /// The shell's Content-Security-Policy (§4.1).
    ///
    /// A markdown file is untrusted input: §3.3 keeps raw HTML, so a document
    /// can put any element it likes into the DOM. Without a policy an
    /// `<img onerror=…>` runs script in the preview's origin, and one web view
    /// serves every tab, so that script outlives a tab switch while the doc
    /// root re-points at the next document.
    ///
    /// `script-src` names the app host and nothing else — no `'unsafe-inline'`,
    /// which is what makes an inline handler inert — and `connect-src 'none'`
    /// stops the page reaching the network at all. `style-src` must keep
    /// `'unsafe-inline'`: KaTeX positions every glyph with a `style` attribute.
    static let contentSecurityPolicy = [
        "default-src 'none'",
        "script-src \(scheme)://app",
        "style-src \(scheme)://app 'unsafe-inline'",
        "img-src \(scheme): data:",
        "font-src \(scheme)://app",
        "connect-src 'none'",
        "object-src 'none'",
        "frame-src 'none'",
        "base-uri 'none'",
        "form-action 'none'",
    ].joined(separator: "; ")

    /// Anything bigger is refused rather than read. A stalled network volume or
    /// a multi-gigabyte file must not become the preview's problem (§12).
    static let maximumResponseBytes = 64 * 1024 * 1024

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

        // Reading on the main actor blocks the UI for as long as the volume
        // takes to answer, which for a network mount is unbounded (§12). The
        // read hops off; `live` is re-checked afterwards because a stop may
        // have arrived while it ran, and messaging a stopped task raises.
        let limit = Self.maximumResponseBytes
        Task { @MainActor [weak self] in
            let data = await Task.detached(priority: .userInitiated) {
                Self.read(file, limit: limit)
            }.value
            guard let self, self.live.contains(token) else { return }
            guard let data else { return self.finish(task, token: token, error: .fileDoesNotExist) }
            self.respond(task, token: token, data: data, mime: Self.mime(for: file))
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        // Messaging a stopped task raises; forget it instead.
        live.remove(ObjectIdentifier(task))
    }

    // MARK: - Reading

    /// Off the main actor. Size is checked before the bytes are pulled in, so
    /// an oversized file costs a `stat` rather than its own length in memory.
    /// Internal rather than private so §13 can assert the cap.
    nonisolated static func read(_ file: URL, limit: Int) -> Data? {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if let size, size > limit { return nil }
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return data.count > limit ? nil : data
    }

    // MARK: - Resolution

    /// Internal rather than private so §13 can test both containment bypasses
    /// directly; nothing outside `AppCore` sees it.
    func resolve(_ url: URL) -> URL? {
        let relative = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path

        // An absolute path the document named itself. §4.1 resolves those
        // wherever they are on disk — the app is unsandboxed and the path was
        // written by the author, not derived from a doc-relative reference.
        if url.host == "file" {
            let candidate = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }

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

        // Containment (§4.1). Both ends are resolved through symlinks *before*
        // they are compared: `standardizedFileURL` folds `..` lexically but
        // follows no link, so one symlink under the document's directory would
        // otherwise serve any file on disk. The comparison is by path
        // component, not by string prefix — `/…/notes-private` is not inside
        // `/…/notes`, however the two paths start.
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let candidate = base.appendingPathComponent(relative)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.pathComponents.starts(with: base.pathComponents) else { return nil }
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    static func mime(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
    }

    // MARK: - Replying

    private func respond(_ task: any WKURLSchemeTask, token: ObjectIdentifier, data: Data, mime: String) {
        guard live.contains(token), let url = task.request.url else { return }
        // An `HTTPURLResponse` rather than a bare `URLResponse`, because the
        // policy above has to arrive as a header: a `<meta>` tag in the shell
        // is honoured only once the parser reaches it, leaving whatever the
        // document put before it unpoliced.
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "\(mime); charset=utf-8",
                "Content-Length": String(data.count),
                "Content-Security-Policy": Self.contentSecurityPolicy,
                "X-Content-Type-Options": "nosniff",
            ]
        )
        guard let response else { return finish(task, token: token, error: .badServerResponse) }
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
