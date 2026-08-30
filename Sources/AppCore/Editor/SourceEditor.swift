import AppKit
import SwiftUI

/// The source pane (§5). Plain text only, one monospace size, find bar on.
struct SourceEditor: NSViewRepresentable {
    @Environment(Workspace.self) private var workspace
    let tab: TabModel

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab) }

    func makeNSView(context: Context) -> NSScrollView {
        let editor = Editor(document: tab.document)
        editor.textView.delegate = context.coordinator
        context.coordinator.connectSync(editor)
        editor.textView.openFiles = { [workspace] urls in
            DocumentActions.open(urls, in: workspace)
        }
        context.coordinator.editor = editor
        return editor.scrollView
    }

    /// One editor serves every tab: it is rebound rather than rebuilt, so the
    /// caret and scroll position are carried on the `TabModel` (§2.4).
    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard let editor = coordinator.editor, coordinator.tab !== tab else { return }

        coordinator.stashViewState(from: editor)
        coordinator.tab = tab
        editor.bind(to: tab.document, selection: tab.selectedRange)
        coordinator.restoreScroll(in: editor)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var tab: TabModel
        var editor: Editor?
        private nonisolated(unsafe) var scrollObserver: NSObjectProtocol?

        init(tab: TabModel) { self.tab = tab }

        deinit {
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        }

        /// Wires this pane into §7: it reports where it is, and accepts being
        /// moved by the other one.
        func connectSync(_ editor: Editor) {
            self.editor = editor
            let clip = editor.scrollView.contentView
            clip.postsBoundsChangedNotifications = true

            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let editor = self.editor else { return }
                    self.stashViewState(from: editor)
                    // Our own scroll, not the reader's (§7.3).
                    guard !editor.isProgrammaticallyScrolling else { return }
                    guard self.tab.sync.shouldDrive(.editor), let line = editor.sourceLineAtTop
                    else { return }
                    // The reader is driving now; stop holding a target the
                    // preview asked for.
                    editor.releaseHeldScroll()
                    self.tab.movePreview?(line)
                }
            }

            tab.moveEditor = { [weak editor] line in
                editor?.scrollToSourceLine(line)
            }
        }

        /// Undo is the document's, not the window's (§2.4). Without this every
        /// tab shares one manager and ⌘Z in one reverts an edit in another.
        func undoManager(for view: NSTextView) -> UndoManager? {
            tab.document.undoManager
        }

        func stashViewState(from editor: Editor) {
            tab.selectedRange = editor.textView.selectedRange()
            tab.editorScroll = Double(editor.scrollView.contentView.bounds.origin.y)
        }

        func restoreScroll(in editor: Editor) {
            scroll(editor, to: tab.editorScroll)
            // TextKit 2 lays out around the viewport, so the document view may
            // still be growing when the scroll lands; repeat once it has.
            let target = tab.editorScroll
            Task { @MainActor in scroll(editor, to: target) }
        }

        private func scroll(_ editor: Editor, to y: Double) {
            editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        }
    }
}

/// The TextKit stack, built explicitly around the document's storage rather
/// than grafted onto a stock text view. Assigning
/// `textContentStorage?.textStorage = document.storage` leaves a second
/// `NSTextContentStorage` observing the same `NSTextStorage`, and typed
/// characters then insert at a stale index — verified: with three editors bound
/// to one document, typing "abcde" stored "edcba" (§2.4).
@MainActor
final class Editor: NSObject, @preconcurrency NSTextStorageDelegate {
    let scrollView = NSScrollView()
    let textView: EditorTextView
    let layoutManager = NSTextLayoutManager()

    /// Monospace, one single size, everywhere (§5.1).
    static let baseFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

    /// What a character with no highlighting on it looks like. `TextFile`
    /// decodes to a plain `String`, so the storage starts with no attributes at
    /// all, and text carrying no `.foregroundColor` is drawn in black — legible
    /// on a light appearance and all but invisible on a dark one, where the
    /// pane's background is `textBackgroundColor` (§11).
    ///
    /// This is the seam M3 takes over: §5.1's tokenizer layers per-construct
    /// attributes on top of these, so it never has to name a colour for "no
    /// token here". The colours are semantic, so they re-resolve when the
    /// appearance changes with no redraw hook of ours in the path.
    static let baseAttributes: [NSAttributedString.Key: Any] =
        [.font: baseFont, .foregroundColor: NSColor.textColor]

    /// The floor every character carries, applied per bind rather than once at
    /// init: one editor serves every tab (§2.4), so attributes set on the view
    /// reach only whichever document happened to be bound at the time.
    /// Attribute-only edits post `.editedAttributes`, not `.editedCharacters`,
    /// so this neither bumps `revision` nor dirties the document.
    ///
    /// It is what guarantees §5's claim that no character is ever left
    /// unattributed — including the lines the highlighter has not settled yet,
    /// which would otherwise draw in 12-point Helvetica black, invisible on a
    /// dark appearance.
    static func applyBaseAttributes(to storage: NSTextStorage) {
        storage.setAttributes(baseAttributes,
                              range: NSRange(location: 0, length: storage.length))
    }

    /// The document currently on screen. Weak: `Document` owns the storage
    /// whose delegate this is, so a strong reference would be a cycle.
    private weak var boundDocument: Document?

    /// What the tokenizer must repaint synchronously; everything past it
    /// settles across later run-loop turns (§5.2).
    var visibleCharacterRange: NSRange {
        guard let content = boundDocument?.contentStorage,
              let viewport = layoutManager.textViewportLayoutController.viewportRange
        else { return NSRange(location: 0, length: 0) }
        let origin = content.documentRange.location
        let start = content.offset(from: origin, to: viewport.location)
        let end = content.offset(from: origin, to: viewport.endLocation)
        return NSRange(location: start, length: max(0, end - start))
    }

    // MARK: - Scroll position (§7.1, editor side)

    /// The fractional source line at the top of the viewport.
    ///
    /// Fractional because §7.2 interpolates: reporting a whole line would make
    /// the preview hold still through a long paragraph and then jump.
    var sourceLineAtTop: Double? {
        guard let document = boundDocument else { return nil }
        let y = scrollView.contentView.bounds.origin.y + textView.textContainerInset.height
        guard let fragment = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: y))
        else { return nil }

        let origin = document.contentStorage.documentRange.location
        let offset = document.contentStorage.offset(from: origin, to: fragment.rangeInElement.location)
        let line = document.highlighter.lineIndex(forCharacter: offset)
        let frame = fragment.layoutFragmentFrame
        guard frame.height > 0 else { return Double(line) }
        let progress = min(max((y - frame.minY) / frame.height, 0), 1)
        return Double(line) + progress
    }

    /// Scrolls so the given fractional source line sits at the top, and keeps
    /// it there while the layout settles.
    ///
    /// TextKit 2 lays out lazily and reports *estimated* geometry for anything
    /// it has not reached (§7.1). The first scroll therefore lands correctly
    /// against the estimate and then slides as the estimate is replaced:
    /// measured on a cold 800-line document, asking for line 120 landed exactly
    /// on it, and 50 ms later the same offset read as line 106.
    ///
    /// So the target is held rather than fired once — re-asserted whenever the
    /// text view's frame changes, which is the signal that more of the document
    /// has been laid out — until the reader takes the wheel back.
    func scrollToSourceLine(_ line: Double) {
        heldSyncLine = line
        applyScroll(to: line)
        holdTarget()
    }

    /// Called when the reader scrolls this pane themselves: the held target is
    /// theirs to override.
    func releaseHeldScroll() {
        heldSyncLine = nil
        settleTask?.cancel()
    }

    private var heldSyncLine: Double?
    private var isScrolling = false

    private func applyScroll(to line: Double) {
        guard !isScrolling, let document = boundDocument else { return }
        let index = max(0, Int(line.rounded(.down)))
        guard let offset = document.highlighter.characterOffset(ofLine: index) else { return }

        let origin = document.contentStorage.documentRange.location
        guard let location = document.contentStorage.location(origin, offsetBy: offset),
              let end = document.contentStorage.location(location, offsetBy: 1) ?? location as NSTextLocation?,
              let range = NSTextRange(location: location, end: end)
        else { return }
        layoutManager.ensureLayout(for: range)

        guard let fragment = layoutManager.textLayoutFragment(for: location) else { return }
        let frame = fragment.layoutFragmentFrame
        let target = frame.minY + (line - Double(index)) * frame.height
                   - textView.textContainerInset.height

        // §7.3: a scroll we made must not come back as input. The bounds
        // notification is delivered on the next run-loop turn, so the flag has
        // to outlive this call — clearing it here left the observer treating
        // our own scroll as the reader taking the wheel, which cancelled the
        // settle passes and left the pane 14 lines short.
        isScrolling = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, target)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        Task { @MainActor [weak self] in self?.isScrolling = false }
    }

    /// True while a scroll this pane made is still settling.
    var isProgrammaticallyScrolling: Bool { isScrolling }

    /// Re-asserts the held target while the layout settles.
    ///
    /// There is no usable completion signal: the text view's frame does not
    /// change (the total height is already estimated), and the viewport layout
    /// controller's delegate slot belongs to the text view itself. So the
    /// target is simply re-applied a few times over a short window, which is
    /// what measurement showed converges — a cold scroll to line 120 read 120,
    /// then 106 once real heights replaced the estimates, then held at 120 from
    /// the first re-assert onward.
    ///
    /// Bounded and cancellable: the reader taking the wheel clears the target,
    /// so this cannot fight them.
    private func holdTarget() {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled, let self, let held = self.heldSyncLine else { return }
                guard let actual = self.sourceLineAtTop, abs(actual - held) > 0.5 else { continue }
                self.applyScroll(to: held)
            }
        }
    }

    private var settleTask: Task<Void, Never>?

    /// Highlighting runs here rather than from a notification: this is the
    /// documented point at which attributes may be applied, and it is already
    /// inside the storage's transaction. Attribute-only edits post
    /// `.editedAttributes`, so the guard also stops this re-entering itself.
    func textStorage(
        _ storage: NSTextStorage,
        didProcessEditing edited: NSTextStorageEditActions,
        range: NSRange,
        changeInLength delta: Int
    ) {
        guard edited.contains(.editedCharacters), let document = boundDocument,
              document.storage === storage
        else { return }
        document.highlighter.edited(storage, range: range, changeInLength: delta,
                                    visible: visibleCharacterRange)
    }

    init(document: Document) {
        let container = NSTextContainer(
            size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        container.widthTracksTextView = true
        textView = EditorTextView(frame: .zero, textContainer: container)
        super.init()

        layoutManager.textContainer = container
        document.attach(layoutManager)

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
        // These two edit the buffer with no model of markdown either (§8.4):
        // smart insert/delete adds and removes spaces around pasted words, and
        // completion can insert a whole word.
        textView.smartInsertDeleteEnabled = false
        textView.isAutomaticTextCompletionEnabled = false

        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.allowsUndo = true
        textView.isEditable = true
        textView.font = Editor.baseFont
        // The view's own defaults, which is what an empty buffer types with —
        // `applyBaseAttributes` covers the characters already in the storage.
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 8, height: 10)

        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        bind(to: document, selection: NSRange(location: 0, length: 0))
    }

    /// Shows another document. The caret is clamped as it is restored: the
    /// live selection belongs to the document that just left, and carrying it
    /// into a shorter one throws NSRangeException on the next keystroke.
    func bind(to document: Document, selection: NSRange) {
        document.attach(layoutManager)
        boundDocument = document
        document.storage.delegate = self
        // The tokenizer layers over these (§5.1). Stamped on only when the
        // highlighter is about to repaint: `setAttributes` over the whole
        // storage flattens it to a single run, which on a rebind that reuses
        // the per-document cache would wipe the colouring instead of keeping
        // it (§2.4).
        if document.highlighter.needsFullPass(for: document.storage) {
            Editor.applyBaseAttributes(to: document.storage)
        }
        document.highlighter.rebuild(document.storage, visible: visibleCharacterRange)
        let length = document.storage.length
        let location = min(max(selection.location, 0), length)
        textView.setSelectedRange(
            NSRange(location: location, length: min(selection.length, length - location))
        )
        // Re-parenting the layout manager changes what the text view *reads*
        // but invalidates nothing it has already *drawn*: no content-change
        // notification is posted, so the viewport keeps the outgoing
        // document's fragments and the text view keeps its height, and the
        // pane goes on showing the previous tab's text. Verified: rebinding a
        // one-line document to a 400-line one left the view 394 pt tall until
        // the viewport was laid out again.
        layoutManager.textViewportLayoutController.layoutViewport()
        textView.needsDisplay = true
    }
}

/// A dropped file belongs in a tab (§9.5). Left alone, the text view accepts
/// the drag itself and pastes the path into the buffer.
final class EditorTextView: NSTextView {
    var openFiles: (@MainActor ([URL]) -> Void)?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        fileURLs(in: sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        fileURLs(in: sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = fileURLs(in: sender)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        openFiles?(urls)
        return true
    }

    private func fileURLs(in sender: any NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }
}
