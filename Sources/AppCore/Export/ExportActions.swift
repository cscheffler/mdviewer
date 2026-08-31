import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// §10's three routes out of the app: a file, the pasteboard, and paper.
@MainActor
public enum ExportActions {
    public static func exportHTML(_ tab: TabModel, settings: SettingsStore, in workspace: Workspace) {
        Task { await exporting(tab, settings: settings, in: workspace) }
    }

    static func exporting(
        _ tab: TabModel, settings: SettingsStore, in workspace: Workspace
    ) async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = suggestedName(for: tab)
        // §8.5's default export folder, when the reader has chosen one. It is
        // *only* the reader's: this used to be overwritten with the containing
        // folder after every successful export, so a folder chosen in Settings
        // survived exactly one export somewhere else. With nothing chosen the
        // panel opens beside the document, which is a better guess than
        // wherever the last unrelated export went.
        let directory = settings.string("app.exportDirectory")
        if !directory.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        } else if let own = tab.document.url?.deletingLastPathComponent() {
            panel.directoryURL = own
        }
        guard await present(panel) == .OK, let destination = panel.url else { return }

        let exporter = Exporter()
        guard let result = await exporter.export(tab, settings: settings) else {
            // The exporter's own reason when it has one — §10's invariant
            // refuses to write a file with an app-only URL left in it, and
            // "could not render" would not tell the reader what to fix.
            workspace.report(exporter.failure ?? "Could not render \(tab.fileName) for export.")
            return
        }
        do {
            try Data(result.html.utf8).write(to: destination, options: .atomic)
        } catch {
            workspace.report(error.localizedDescription)
        }
    }

    /// §10's Copy as HTML: a fragment, for pasting into mail. Both flavours go
    /// on the pasteboard — the HTML for a client that understands it, and the
    /// plain text so one that does not still receives something legible.
    public static func copyAsHTML(_ tab: TabModel, settings: SettingsStore, in workspace: Workspace) {
        Task {
            let exporter = Exporter()
            guard let result = await exporter.export(tab, settings: settings) else {
                workspace.report(exporter.failure
                    ?? "Could not render \(tab.fileName) for copying.")
                return
            }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(result.fragment, forType: .html)
            pasteboard.setString(tab.document.text, forType: .string)
        }
    }

    /// §10's print, through the web view's own machinery so the print
    /// stylesheet and the rendered page are the ones the reader has been
    /// looking at. Save as PDF is a button in that panel, not a separate route.
    public static func print(_ tab: TabModel, settings: SettingsStore, in workspace: Workspace) {
        Task {
            let exporter = Exporter()
            guard let result = await exporter.export(tab, settings: settings) else {
                workspace.report(exporter.failure
                    ?? "Could not render \(tab.fileName) for printing.")
                return
            }
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: Exporter.renderWidth, height: 1400))
            let printer = PrintHost(webView: webView, title: tab.fileName)
            printer.run(html: result.html)
        }
    }

    static func suggestedName(for tab: TabModel) -> String {
        let base = tab.document.url?.deletingPathExtension().lastPathComponent
            ?? tab.document.displayName
        return base + ".html"
    }

    private static func present(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
        guard let host = MainWindow.sheetHost else { return panel.runModal() }
        return await panel.beginSheetModal(for: host)
    }
}

/// Keeps a web view alive until its print operation has run. A `WKWebView` that
/// goes out of scope mid-load prints an empty page.
@MainActor
final class PrintHost: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private let title: String
    private var retained: PrintHost?

    init(webView: WKWebView, title: String) {
        self.webView = webView
        self.title = title
        super.init()
        webView.navigationDelegate = self
    }

    func run(html: String) {
        retained = self
        webView.loadHTMLString(html, baseURL: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        let operation = webView.printOperation(with: info)
        operation.jobTitle = title
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        if let host = MainWindow.sheetHost {
            operation.runModal(for: host, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
        }
        retained = nil
    }
}
