import AppKit
import SwiftUI

/// The source pane (§5). Plain text only, one monospace size, find bar on.
struct SourceEditor: NSViewRepresentable {
    let document: Document

    func makeCoordinator() -> Coordinator { Coordinator(document: document) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }

        // The document's storage is the single source of truth (§2.4).
        textView.textContentStorage?.textStorage = document.storage

        // Plain text only. NSTextView defaults to rich text, so a paste from a
        // word processor would carry its fonts and sizes into the buffer and
        // break the brief's "no font size changes on the right" (§5).
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false

        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.allowsUndo = true
        textView.isEditable = true
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.delegate = context.coordinator

        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.textContentStorage?.textStorage !== document.storage {
            textView.textContentStorage?.textStorage = document.storage
            context.coordinator.document = document
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var document: Document
        init(document: Document) { self.document = document }

        func textDidChange(_ notification: Notification) {
            document.noteEdited()
        }
    }
}
