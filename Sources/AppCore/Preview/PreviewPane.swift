import SwiftUI
import WebKit

/// The rendered pane (§4). M0 shows the source as escaped text so the two
/// panes can be seen side by side; M1 replaces the body with real HTML from
/// the pipeline.
struct PreviewPane: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")
        webView.loadHTMLString(Self.page(for: text), baseURL: nil)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastText != text {
            context.coordinator.lastText = text
            webView.loadHTMLString(Self.page(for: text), baseURL: nil)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastText: String?
    }

    static func page(for text: String) -> String {
        """
        <!doctype html><meta charset="utf-8">
        <style>
          :root { color-scheme: light dark; }
          body { font: 15px/1.6 -apple-system, system-ui, sans-serif;
                 margin: 0; padding: 22px 26px; }
          pre  { white-space: pre-wrap; word-wrap: break-word; margin: 0;
                 font: 13px/1.5 ui-monospace, SFMono-Regular, monospace; }
          .placeholder { opacity: .5; font-style: italic; }
        </style>
        <body>\(text.isEmpty
            ? "<p class='placeholder'>Nothing to preview yet.</p>"
            : "<pre>\(escape(text))</pre>")</body>
        """
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}
