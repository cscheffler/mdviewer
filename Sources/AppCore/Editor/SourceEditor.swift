import AppKit
import SwiftUI
import WebKit

/// The source pane (§5). Plain text only, one monospace size, find bar on.
struct SourceEditor: NSViewRepresentable {
    @Environment(Workspace.self) private var workspace
    @Environment(SettingsStore.self) private var settings
    let tab: TabModel

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab) }

    func makeNSView(context: Context) -> NSScrollView {
        let editor = Editor(document: tab.document)
        editor.textView.delegate = context.coordinator
        context.coordinator.settings = settings
        context.coordinator.workspace = workspace
        context.coordinator.connectSync(editor)
        editor.textView.openFiles = { [workspace] urls in
            DocumentActions.open(urls, in: workspace)
        }
        editor.apply(settings.editorSettings)
        return editor.scrollView
    }

    /// One editor serves every tab: it is rebound rather than rebuilt, so the
    /// caret and the sync position are carried on the `TabModel` (§2.4).
    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.settings = settings
        context.coordinator.workspace = workspace
        context.coordinator.show(tab)
        context.coordinator.editor?.apply(settings.editorSettings)
        // §11: keyboard-only pane switching. Registered here rather than once,
        // because one editor serves every tab and a switch rebinds it (§2.4).
        tab.focusOtherPane = { [weak scrollView] in
            guard let window = scrollView?.window, let editor = scrollView?.documentView
            else { return }
            let editorHasFocus = window.firstResponder === editor
                || (window.firstResponder as? NSView)?.isDescendant(of: editor) == true
            if editorHasFocus {
                // The preview is a web view; asking it to take focus is enough
                // for the keyboard to reach the page's own scrolling.
                if let web = Self.preview(in: window) { window.makeFirstResponder(web) }
            } else {
                window.makeFirstResponder(editor)
            }
        }
        // §6.5's toggle. Pushed on every update because one highlighter serves
        // each document and the toggle is global.
        context.coordinator.refreshTypography()
        context.coordinator.takeFocusIfIdle(scrollView, tab: tab)
    }

    /// The window's web view, wherever the split has put it.
    @MainActor
    static func preview(in window: NSWindow) -> WKWebView? {
        func search(_ view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            for child in view.subviews { if let found = search(child) { return found } }
            return nil
        }
        return window.contentView.flatMap(search)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var tab: TabModel
        var editor: Editor?
        /// Pushed from `updateNSView`: §6.5's popover has to run the same rules
        /// and the same ignore list the command does, and the coordinator is
        /// built before there is any environment to read them from.
        var settings: SettingsStore?
        var workspace: Workspace?
        private var popover: NSPopover?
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
                    self.report(from: editor)
                }
            }
            registerMover(for: tab, editor: editor)
            // §7.2, on the path that had none. A view-mode switch changes the
            // `_ConditionalContent` branch in `DocumentPane`, so SwiftUI tears
            // this text view down and builds another — and the new one starts
            // at the top. The preview survives the same rebuild because its
            // coordinator begins with `tab == nil` and therefore runs `adopt`
            // → `pendingRestoreLine`; this one is built with the tab already
            // set, so `show(_:)` early-returns and `restoreScroll` was never
            // reached. Verified in the running app, in both directions: the
            // source snapped to `---` at the front matter while the preview
            // held Section 3, and they stayed disagreeing until one was
            // scrolled.
            //
            // Read here, not at restore time: the fresh view reports its own
            // position as the layout settles, and `stashViewState` would have
            // written line 1 over the line being restored to.
            pendingRestoreLine = tab.syncLine
        }

        /// Where this pane must land when it is *built*, as opposed to rebound.
        private var pendingRestoreLine: Double?

        /// The whole of `updateNSView`'s work, on the coordinator rather than
        /// the representable, so §13 can drive a tab switch without a SwiftUI
        /// `Context` — the one regression a model-level tab test cannot catch.
        func show(_ tab: TabModel) {
            guard let editor else { return }
            // On every update, not once at creation. `makeNSView` runs for the
            // first tab only — one editor serves them all — so registering the
            // mover there left preview→editor sync dead in every tab after it:
            // the preview scrolled two screens and the source pane never moved.
            registerMover(for: tab, editor: editor)
            if let line = pendingRestoreLine, self.tab === tab {
                pendingRestoreLine = nil
                // Held rather than fired once: the view has just been built and
                // TextKit 2's height estimates are still settling (§7.1).
                editor.scroll(to: .line(line))
            }
            guard self.tab !== tab else { return }
            stashViewState(from: editor)
            self.tab = tab
            // Laying the incoming document out clamps the clip origin — the
            // outgoing document's offset is past the end of a shorter one — and
            // that bounds change is delivered *synchronously*, from inside
            // `bind`. Stashed, it wrote a position belonging to neither
            // document over the one about to be restored: measured by hand,
            // switching away from the end of a long file put the other tab on
            // its last note instead of where it was left (§7.2).
            isRebinding = true
            editor.bind(to: tab.document, selection: tab.selectedRange)
            isRebinding = false
            restoreScroll(in: editor)
        }

        private var isRebinding = false

        private func registerMover(for tab: TabModel, editor: Editor) {
            tab.moveEditor = { [weak editor] target in editor?.scroll(to: target) }
            editor.textView.clickedAt = { [weak self] offset in
                self?.presentTypographyPopover(at: offset)
            }
        }

        /// §6.5's toggle and ignore list, pushed into the pass that paints.
        func refreshTypography() {
            guard let settings, let editor else { return }
            editor.applyTypography(
                settings.highlightsTypography ? settings.typographyRules : nil,
                ignores: TypographyActions.ignores(for: tab, in: settings))
        }

        /// §6.5: click a mark → a popover showing before and after, with **Fix**
        /// and **Ignore**. Nothing offered this before; the confirm sheet was
        /// the only route to an Ignore, and it is unreachable in the default
        /// automatic mode.
        ///
        /// The storage is asked first, which is a constant-time attribute
        /// lookup: the engine below is a whole-document lex, and running it on
        /// every click in a 10,000-line file is not something §12 has room for.
        private func presentTypographyPopover(at offset: Int) {
            popover?.performClose(nil)
            popover = nil
            guard let editor, let settings, let workspace,
                  settings.highlightsTypography,
                  let storage = editor.textView.textStorage, storage.length > 0
            else { return }
            // `mouseDown` returns only once the text view has finished tracking,
            // so a *drag* that began on a mark arrives here too. Selecting a
            // paragraph that starts with a quote should not pop a panel over
            // the thing being selected.
            guard editor.textView.selectedRange().length == 0 else { return }
            let probe = min(max(0, offset), storage.length - 1)
            let marked = storage.attribute(LiveMarks.markKey, at: probe, effectiveRange: nil) != nil
                ? probe
                : (probe > 0
                    && storage.attribute(LiveMarks.markKey, at: probe - 1, effectiveRange: nil) != nil
                    ? probe - 1 : nil)
            let target = tab
            guard let marked,
                  let hit = TypographyActions.suggestion(at: marked, in: target, settings: settings)
            else { return }

            let content = TypographyPopover(
                tab: target, substitution: hit,
                fix: { [weak self] in
                    TypographyActions.fix(hit, in: target, settings: settings)
                    self?.finishPopover()
                },
                ignore: { [weak self] in
                    TypographyActions.ignore(hit, in: target, settings: settings)
                    self?.finishPopover()
                }
            )
            .environment(workspace)
            .environment(settings)

            let shown = NSPopover()
            shown.behavior = .transient
            shown.contentViewController = NSHostingController(rootView: content)
            shown.show(relativeTo: editor.rect(of: hit.range), of: editor.textView,
                       preferredEdge: .maxY)
            popover = shown
        }

        private func finishPopover() {
            popover?.performClose(nil)
            popover = nil
            refreshTypography()
            recount()
        }

        /// Puts the keyboard in the source pane when nothing else has it.
        ///
        /// The only `makeFirstResponder` in the app was inside `focusOtherPane`
        /// (⌥⌘\), so nothing ever assigned focus at launch or on ⌘N: verified
        /// with the app frontmost and the AX value read back after every
        /// keystroke, the buffer was byte-identical afterwards, and there was
        /// no caret to say why. §1's definition of done is "⌘N, type, ⌘S".
        ///
        /// Two triggers, and no others. `wantsEditorFocus` is ⌘N asking
        /// explicitly. Otherwise the window's first responder must be the
        /// *window itself* — what AppKit leaves when nothing inside it has been
        /// focused, which is exactly the launch state. Once anything holds
        /// focus, including the preview after ⌥⌘\ or the find bar, this does
        /// nothing: the reader's choice of pane is theirs, not ours.
        func takeFocusIfIdle(_ scrollView: NSScrollView, tab: TabModel) {
            guard let editor = scrollView.documentView else { return }
            guard let window = scrollView.window else {
                // The first update runs before the view is in a window, which
                // is the launch case — the one that matters most. Retried once
                // per update rather than looped, so a pane that never gets a
                // window costs one dispatch.
                guard !awaitingWindow else { return }
                awaitingWindow = true
                DispatchQueue.main.async { [weak self, weak scrollView] in
                    guard let self else { return }
                    self.awaitingWindow = false
                    guard let scrollView, scrollView.window != nil else { return }
                    self.takeFocusIfIdle(scrollView, tab: tab)
                }
                return
            }
            let asked = tab.wantsEditorFocus
            tab.wantsEditorFocus = false
            guard asked || window.firstResponder === window else { return }
            window.makeFirstResponder(editor)
        }

        private var awaitingWindow = false

        /// §6.5's toolbar count, recomputed off-main behind a debounce.
        func recount() {
            guard let settings else { return }
            tab.recountSuggestions(rules: settings.typographyRules,
                                   ignores: TypographyActions.ignores(for: tab, in: settings))
        }

        /// Reports where the reader has scrolled this pane to (§7.3).
        private func report(from editor: Editor) {
            guard !isRebinding else { return }
            // Stashed for whatever moved the pane, ours included: it is what a
            // tab switch restores to, and a position reached by following the
            // preview is just as much where this tab is (§7.2).
            stashViewState(from: editor)
            // Our own scroll, not the reader's.
            guard !editor.isProgrammaticallyScrolling else { return }
            // The reader touching the pane is the signal to stop fighting them,
            // and it comes *before* the driver test rather than after it.
            // `shouldDrive` can refuse — the other pane may still hold the
            // wheel — and a held target that survives the refusal simply undoes
            // the reader's scroll: measured, the pane was dragged back to line
            // 300 sixty milliseconds after they moved it, with no way to win.
            //
            // It is their *input* that releases it, though, and not motion of
            // any kind. A rebind clamps the origin as the incoming document's
            // height settles, several times over; treating that as the reader
            // cancelled the restore and drove a tab the reader had never
            // scrolled to the end of its document (§7.2).
            if editor.isUserScrolling { editor.releaseHeldScroll() }
            guard tab.sync.shouldDrive(.editor, userInitiated: editor.isUserScrolling)
            else { return }
            // Sync aligns tops, so the pane needing fewer pixels per line runs
            // out of document first; at the limit, drive the follower to its
            // own limit so the two documents end together (§7.2).
            if editor.isAtEnd {
                tab.movePreview?(.end)
            } else if let line = editor.sourceLineAtTop {
                tab.movePreview?(.line(line))
            }
        }

        /// Undo is the document's, not the window's (§2.4). Without this every
        /// tab shares one manager and ⌘Z in one reverts an edit in another.
        func undoManager(for view: NSTextView) -> UndoManager? {
            tab.document.undoManager
        }

        /// §6.4's scope and §6.5's three keystrokes all read
        /// `tab.selectedRange`, and until this existed nothing wrote it except
        /// a tab switch and a scroll: clicking a paragraph and pressing ⌃⌘T
        /// silently widened the scope to the whole file (verified live with
        /// real clicks and AX readback on HEAD 7b79214).
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor, notification.object as AnyObject === editor.textView else { return }
            tab.selectedRange = editor.textView.selectedRange()
        }

        func stashViewState(from editor: Editor) {
            tab.selectedRange = editor.textView.selectedRange()
            if let line = editor.sourceLineAtTop { tab.syncLine = line }
        }

        func restoreScroll(in editor: Editor) {
            // By line, not by pixels. TextKit 2 replaces its height estimates
            // as it lays the document out, so the offset that meant line 183.5
            // on the way out meant 151.1 on the way back (§7.1). `scroll(to:)`
            // holds the line while those estimates settle.
            editor.scroll(to: .line(tab.syncLine))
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
    let scrollView = EditorScrollView()
    let textView: EditorTextView
    let layoutManager = NSTextLayoutManager()

    /// Monospace, one single size, everywhere (§5.1) — but *which* size and
    /// family is §8.4's to choose. Mutable rather than a `let` because
    /// `SourceTheme` derives its bold and italic faces from it and the
    /// highlighter reads it per token: one source of truth, changed in one
    /// place, and everything downstream follows.
    static var baseFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) {
        didSet {
            guard baseFont != oldValue else { return }
            SourceTheme.fontDidChange()
        }
    }

    /// §8.4's line height, as a multiple. Carried on the base attributes, so
    /// every character has it — including the ones the highlighter repaints.
    static var lineHeightMultiple: CGFloat = 1.3
    static var tabWidth: CGFloat = 4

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
    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: baseFont, .foregroundColor: NSColor.textColor, .paragraphStyle: baseParagraph]
    }

    /// Rebuilt only when a setting changes: the highlighter sets attributes per
    /// token, and allocating a paragraph style on each one showed up in §12's
    /// budget on a large document.
    static var baseParagraph: NSParagraphStyle = Editor.makeParagraph()

    static func makeParagraph() -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = lineHeightMultiple
        // A tab is `tabWidth` *characters* of this monospace face, which is the
        // only reading that means anything in a fixed-pitch grid.
        let advance = baseFont.advancement(forGlyph: NSGlyph(baseFont.glyph(withName: "space")))
        let width = (advance.width > 0 ? advance.width : baseFont.pointSize * 0.6) * tabWidth
        style.defaultTabInterval = width
        style.tabStops = []
        return style.copy() as! NSParagraphStyle
    }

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

    // MARK: - Scroll position (§7.1, §7.2, editor side)

    /// The editor's own anchor cache: `(line, yOffset)` for a window of
    /// laid-out fragments (§7.1).
    ///
    /// Deriving it for the whole document is not free — `NSTextLayoutManager`
    /// lays out lazily around the viewport and reports estimated geometry
    /// elsewhere — so the cache covers the window interpolation actually needs
    /// and is rebuilt when the window moves, when the text changes, or when a
    /// rewrap or a settling layout moves the fragments under it.
    ///
    /// One layout fragment is one source line, and its frame is that line's own
    /// extent, so the map handed to `ScrollMap` has the same shape as the
    /// preview's: a block, then the gap to the next. That is also what makes
    /// §13's parity test worth anything — it compares the page's interpolation
    /// against the code this pane actually runs on, not against a spare copy.
    private var cachedMap = ScrollMap([])
    private var cachedSpan: ClosedRange<Double>?
    private var cachedGeometry = CGSize.zero

    /// The fragments have moved; the next query rebuilds.
    func invalidateAnchorCache() { cachedSpan = nil }

    /// The clip origin in the text container's coordinates.
    ///
    /// Container coordinates are view coordinates *minus* the container origin,
    /// not plus. With the sign the wrong way round, clip origin 0 — line 1
    /// sitting exactly at the top of the viewport — reported line 1.62: the
    /// 10 pt inset read as 1.2 lines of scroll, in both directions, on top of
    /// whatever the other pane's own error was.
    private var viewportTop: Double {
        Double(scrollView.contentView.bounds.origin.y - textView.textContainerOrigin.y)
    }

    /// The fractional source line at the top of the viewport, 1-indexed.
    ///
    /// Fractional because §7.2 interpolates: reporting a whole line would make
    /// the preview hold still through a long paragraph and then jump.
    /// 1-indexed because that is the origin of `data-src-line` (§3.4) and so of
    /// everything crossing the bridge; the highlighter's own line *index*
    /// counts from zero, and handing that across left every line one out, in
    /// both directions, permanently.
    var sourceLineAtTop: Double? {
        anchorMap(covering: viewportTop)?.line(atOffset: viewportTop)
    }

    /// True when the pane cannot scroll any further down (§7.2).
    var isAtEnd: Bool {
        let limit = maxScrollY
        return limit > 0 && Double(scrollView.contentView.bounds.origin.y) >= limit - 0.5
    }

    /// `NSClipView.scroll(to:)` does not constrain the origin, so an unclamped
    /// target strands the last line mid-pane above empty space — a position the
    /// reader cannot produce, and one the preview asks for routinely near the
    /// end of a document: measured at offset 4424 against a maximum of 4045.
    private var maxScrollY: Double {
        let documentHeight = Double(scrollView.documentView?.frame.height ?? 0)
        return max(0, documentHeight - Double(scrollView.contentView.bounds.height))
    }

    /// True when the reader's own input caused the motion now being reported
    /// (§7.3).
    ///
    /// The bounds notification arrives a run-loop turn after the event behind
    /// it, so the verdict is a short freshness window rather than a flag. Our
    /// own programmatic scrolls are excluded before this is ever consulted.
    var isUserScrolling: Bool { Date().timeIntervalSince(lastUserInput) < 0.4 }

    private var lastUserInput = Date.distantPast

    func noteUserInput() {
        lastUserInput = Date()
        // Whatever we last asked for, the reader has superseded it: a later
        // bounds change at that same offset is theirs now, not ours.
        programmaticOrigin = nil
    }

    /// Scrolls so the given target sits at the top, and keeps it there while
    /// the layout settles.
    ///
    /// TextKit 2 lays out lazily and reports *estimated* geometry for anything
    /// it has not reached (§7.1). The first scroll therefore lands correctly
    /// against the estimate and then slides as the estimate is replaced:
    /// measured on a cold 800-line document, asking for line 120 landed exactly
    /// on it, and 50 ms later the same offset read as line 106.
    ///
    /// So the target is held rather than fired once — re-asserted a few times
    /// over a short window — until the reader takes the wheel back.
    func scroll(to target: ScrollTarget) {
        heldTarget = target
        apply(target)
        holdTarget()
    }

    /// Called when the reader scrolls this pane themselves: the held target is
    /// theirs to override.
    func releaseHeldScroll() {
        heldTarget = nil
        settleTask?.cancel()
    }

    private var heldTarget: ScrollTarget?
    private var isScrolling = false

    private func apply(_ target: ScrollTarget) {
        switch target {
        case .end:
            scrollClipped(to: maxScrollY)
        case .line(let line):
            if let containerY = containerOffset(forLine: line) {
                scrollClipped(to: containerY + Double(textView.textContainerOrigin.y))
            } else if line >= Double(boundDocument?.highlighter.lineCount ?? 0) {
                // A line starting at the very end of the storage has no
                // fragment to measure, and returning silently left the last
                // line of the document unreachable from the preview. The end of
                // the pane is the honest answer (§7.2) — but only for a line
                // that really is at the end: a lookup that fails because the
                // layout is not ready yet is retried by the held target, not
                // answered by jumping to the bottom of the document.
                scrollClipped(to: maxScrollY)
            }
        }
    }

    /// Where the given fractional source line sits, in container coordinates.
    private func containerOffset(forLine line: Double) -> Double? {
        guard let document = boundDocument else { return nil }
        let count = document.highlighter.lineCount
        guard count > 0 else { return nil }
        // Clamped: every line the page can emit as an anchor has to be
        // reachable here, the terminal one past the last block included (§7.2).
        let index = min(max(0, Int(line.rounded(.down)) - 1), count - 1)
        let content = document.contentStorage
        guard let offset = document.highlighter.characterOffset(ofLine: index),
              let location = content.location(content.documentRange.location, offsetBy: offset)
        else { return nil }
        // The target is somewhere else in the document, so the cached window is
        // of no use and would be wrong to keep.
        invalidateAnchorCache()
        return anchorWindow(from: location)?.offset(forLine: line)
    }

    /// True when the motion being reported is one this pane made (§7.3).
    ///
    /// Two answers, because a flag alone is a race: the bounds notification is
    /// delivered a run-loop turn after the scroll that caused it, on the same
    /// turn the flag is cleared, and whichever wins is a matter of load. Losing
    /// it means our own scroll reads as the reader taking the wheel, which
    /// cancels the held target and leaves the pane wherever the first estimate
    /// put it — measured, an incoming tab stayed on line 1 while the preview
    /// asked for 150. So the position we last asked for is remembered as well,
    /// and any bounds change that lands on it is ours whenever it arrives.
    var isProgrammaticallyScrolling: Bool {
        if isScrolling { return true }
        guard let origin = programmaticOrigin else { return false }
        return abs(Double(scrollView.contentView.bounds.origin.y) - origin) < 0.5
    }

    private var programmaticOrigin: Double?

    private func scrollClipped(to y: Double) {
        // §7.3: a scroll we made must not come back as input. The bounds
        // notification is delivered on the next run-loop turn, so the flag has
        // to outlive this call — clearing it here left the observer treating
        // our own scroll as the reader taking the wheel, which cancelled the
        // settle passes and left the pane 14 lines short.
        isScrolling = true
        let clamped = min(max(0, y), maxScrollY)
        programmaticOrigin = clamped
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        Task { @MainActor [weak self] in self?.isScrolling = false }
    }

    /// The map covering `y`, rebuilt if the cache does not.
    private func anchorMap(covering y: Double) -> ScrollMap? {
        if let span = cachedSpan, span.contains(y), cachedGeometry == textView.frame.size {
            return cachedMap
        }
        // Clamped into the laid-out region: rubber-banding past either end asks
        // for a point no fragment covers, and the answer there is the first or
        // last line, not nothing.
        let used = Double(layoutManager.usageBoundsForTextContainer.maxY)
        let probe = min(max(0, y), max(0, used - 1))
        guard let fragment = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: probe))
        else { return nil }
        return anchorWindow(from: fragment.rangeInElement.location)
    }

    /// Builds — and caches — the anchor window starting at `location`.
    @discardableResult
    private func anchorWindow(from location: NSTextLocation) -> ScrollMap? {
        guard let document = boundDocument else { return nil }
        let content = document.contentStorage
        let origin = content.documentRange.location
        var anchors: [Anchor] = []
        var top = Double.infinity
        var bottom = -Double.infinity
        // A viewport either side, so an ordinary scroll stays inside the window
        // and the map is not rebuilt per event (§12).
        let wanted = max(Double(scrollView.contentView.bounds.height) * 2, 400)
        layoutManager.enumerateTextLayoutFragments(
            from: location, options: [.ensuresLayout]
        ) { fragment in
            let frame = fragment.layoutFragmentFrame
            let offset = content.offset(from: origin, to: fragment.rangeInElement.location)
            let line = document.highlighter.lineIndex(forCharacter: offset) + 1
            anchors.append(Anchor(line: line, top: Double(frame.minY),
                                  height: Double(frame.height)))
            top = min(top, Double(frame.minY))
            bottom = max(bottom, Double(frame.maxY))
            return bottom - top < wanted
        }
        guard !anchors.isEmpty, top <= bottom else { return nil }
        cachedMap = ScrollMap(anchors)
        cachedSpan = top...bottom
        cachedGeometry = textView.frame.size
        return cachedMap
    }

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
    /// Bounded and cancellable: the reader's own input clears the target, so
    /// this cannot fight them.
    private func holdTarget() {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled, let self, let held = self.heldTarget else { return }
                // The fragments have moved under the cache — that is the whole
                // reason this pass exists (§7.1).
                self.invalidateAnchorCache()
                if !self.isOn(held) { self.apply(held) }
            }
        }
    }

    /// Whether the pane is already where the target asks.
    private func isOn(_ target: ScrollTarget) -> Bool {
        switch target {
        case .end:
            return isAtEnd
        case .line(let line):
            guard let actual = sourceLineAtTop else { return false }
            return abs(actual - line) <= 0.5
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
        // Every fragment below the edit has moved (§7.1).
        invalidateAnchorCache()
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
        // What an empty buffer types with — set as *typing* attributes, never
        // through `textView.font` / `.textColor`.
        //
        // Those two are `NSText` whole-storage setters: each writes its
        // attribute across every character of the bound storage, and the
        // document's storage arrives already highlighted, because the
        // line-state cache and its attributes live on the document (§2.4).
        // Using them here repainted the whole buffer plain black regular
        // monospace, and `bind(to:selection:)` declined to repair it because
        // `needsFullPass` is false for a storage whose text has not changed.
        // Reproduced in the running app: View ▸ Rendered Only then View ▸ Split
        // drops and rebuilds the pane, so `makeNSView` builds a *second*
        // `Editor` over the same document — and every colour and font trait in
        // §5.1's palette was gone for the rest of the document's session, with
        // the code-span *backgrounds* left behind, which is the signature of
        // these setters rather than of `applyBaseAttributes`. Setting the
        // defaults before the attach is not an option either: under TextKit 2
        // `layoutManager.textContainer = container` has already taken the
        // container off the text view's own storage, so there is no throwaway
        // buffer to write to and `textView.font` throws on the nil storage.
        textView.typingAttributes = Editor.baseAttributes
        textView.defaultParagraphStyle = Editor.baseParagraph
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
        // §7.3 needs to know which scrolls the reader made, and a bounds
        // change cannot say: the event that caused it can.
        scrollView.userInput = { [weak self] in self?.noteUserInput() }
        textView.userInput = { [weak self] in self?.noteUserInput() }

        bind(to: document, selection: NSRange(location: 0, length: 0))
    }

    /// Shows another document. The caret is clamped as it is restored: the
    /// live selection belongs to the document that just left, and carrying it
    /// into a shorter one throws NSRangeException on the next keystroke.
    /// §8.4, applied to the one editor every tab shares.
    ///
    /// The metrics are static because `SourceTheme` and the highlighter derive
    /// from them, so changing one has to invalidate everything already painted
    /// — hence the repaint below rather than a plain property write.
    func apply(_ settings: EditorSettings) {
        let font = settings.font
        let metricsChanged = Editor.baseFont != font
            || Editor.lineHeightMultiple != CGFloat(settings.lineHeight)
            || Editor.tabWidth != CGFloat(settings.tabWidth)

        Editor.baseFont = font                      // rebuilds the theme's faces
        Editor.lineHeightMultiple = CGFloat(settings.lineHeight)
        Editor.tabWidth = CGFloat(settings.tabWidth)

        if metricsChanged {
            Editor.baseParagraph = Editor.makeParagraph()
            textView.font = font
            textView.defaultParagraphStyle = Editor.baseParagraph
            if let document = boundDocument {
                // Every character carries the old font in its attributes, so
                // nothing changes on screen until they are stamped again — and
                // the highlighter's cached spans describe the old faces, so it
                // has to run from scratch rather than from its cache.
                Editor.applyBaseAttributes(to: document.storage)
                document.highlighter.invalidate()
                document.highlighter.rebuild(document.storage, visible: visibleCharacterRange)
            }
            invalidateAnchorCache()
            layoutManager.textViewportLayoutController.layoutViewport()
            textView.needsDisplay = true
        }

        // Soft wrap. The container has to stop tracking the view's width *and*
        // be given unbounded width, or the text keeps wrapping at the old one.
        if let container = textView.textContainer {
            container.widthTracksTextView = settings.softWrap
            if !settings.softWrap {
                container.size = CGSize(width: CGFloat.greatestFiniteMagnitude,
                                        height: CGFloat.greatestFiniteMagnitude)
            }
        }
        textView.isHorizontallyResizable = !settings.softWrap
        textView.autoresizingMask = settings.softWrap ? [.width] : []
        scrollView.hasHorizontalScroller = !settings.softWrap

        // §8.4's substitutions, each individually toggleable and each off by
        // default because none of them has a model of markdown (§3.2).
        textView.isContinuousSpellCheckingEnabled = settings.spellCheck
        textView.isAutomaticQuoteSubstitutionEnabled = settings.smartQuotes
        textView.isAutomaticDashSubstitutionEnabled = settings.smartDashes
        textView.isAutomaticTextReplacementEnabled = settings.textReplacement
        textView.isAutomaticSpellingCorrectionEnabled = settings.spellingCorrection
        textView.smartInsertDeleteEnabled = settings.smartInsertDelete
        textView.isAutomaticTextCompletionEnabled = settings.textCompletion
    }

    /// §6.5: turning the marks on or off repaints, because they are painted
    /// by the same pass that paints everything else. So does adding an ignore —
    /// the mark the reader just dismissed has to stop being painted.
    func applyTypography(_ rules: TypographyRules?, ignores: [IgnoredSubstitution] = []) {
        guard let document = boundDocument else { return }
        guard document.highlighter.typographyRules != rules
            || document.highlighter.typographyIgnores != ignores else { return }
        document.highlighter.typographyRules = rules
        document.highlighter.typographyIgnores = ignores
        document.highlighter.invalidate()
        document.highlighter.rebuild(document.storage, visible: visibleCharacterRange)
    }

    /// Where a character range sits in the text view, for §6.5's popover.
    func rect(of range: Range<Int>) -> NSRect {
        let nsRange = NSRange(location: range.lowerBound, length: max(1, range.count))
        let screen = textView.firstRect(forCharacterRange: nsRange, actualRange: nil)
        guard let window = textView.window, screen != .zero else {
            return NSRect(origin: .zero, size: NSSize(width: 1, height: 1))
        }
        return textView.convert(window.convertFromScreen(screen), from: nil)
    }

    /// Puts the caret somewhere and shows it. §6.5's ⌃⌘] / ⌃⌘[ computed a
    /// target and wrote it to a model property nothing read back, so the caret
    /// never moved.
    func select(_ range: NSRange) {
        let length = textView.textStorage?.length ?? 0
        let location = min(max(range.location, 0), length)
        textView.setSelectedRange(
            NSRange(location: location, length: min(max(0, range.length), length - location)))
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    func bind(to document: Document, selection: NSRange) {
        document.attach(layoutManager)
        // The hooks belong to whichever document is on screen: one editor
        // serves every tab (§2.4), so the outgoing one must not keep a caret
        // handler that would move *this* view.
        if boundDocument !== document { boundDocument?.editorHooks = EditorHooks() }
        boundDocument = document
        var hooks = EditorHooks()
        hooks.breakUndoCoalescing = { [weak self] in self?.textView.breakUndoCoalescing() }
        hooks.select = { [weak self] range in self?.select(range) }
        document.editorHooks = hooks
        // The window the cache covers belongs to the document that just left.
        invalidateAnchorCache()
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

/// Reports the reader's own scrolls to §7.3.
///
/// A bounds change looks the same whoever caused it — a flick, a settling
/// layout, our own follow of the other pane — and the driver rule needs to tell
/// them apart, because refusing real input inside the idle window drops the
/// gesture outright. The event behind the scroll is the only thing that knows.
/// `scrollWheel` covers the trackpad and the wheel, momentum frames included;
/// dragging the scroller knob arrives only as a live-scroll notification.
final class EditorScrollView: NSScrollView {
    var userInput: (@MainActor () -> Void)?
    private nonisolated(unsafe) var liveScroll: [any NSObjectProtocol] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        for name in [Self.willStartLiveScrollNotification, Self.didLiveScrollNotification] {
            liveScroll.append(NotificationCenter.default.addObserver(
                forName: name, object: self, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.userInput?() }
            })
        }
    }

    required init?(coder: NSCoder) { fatalError("SourceEditor builds this in code") }

    deinit { for token in liveScroll { NotificationCenter.default.removeObserver(token) } }

    override func scrollWheel(with event: NSEvent) {
        userInput?()
        super.scrollWheel(with: event)
    }
}

/// A dropped file belongs in a tab (§9.5). Left alone, the text view accepts
/// the drag itself and pastes the path into the buffer.
final class EditorTextView: NSTextView {
    var openFiles: (@MainActor ([URL]) -> Void)?

    /// Keyboard and mouse scroll the pane too — Page Down, a caret moved past
    /// the last visible line, a selection dragged past the edge — and §7.3
    /// counts all of it as the reader driving.
    var userInput: (@MainActor () -> Void)?

    /// §6.5's click-a-mark, in character offsets.
    var clickedAt: (@MainActor (Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        userInput?()
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        userInput?()
        super.mouseDown(with: event)
        // After `super`, so the caret has already moved: a popover that
        // appeared before the click landed would be anchored to the previous
        // selection.
        guard event.clickCount == 1 else { return }
        clickedAt?(characterIndexForInsertion(at: convert(event.locationInWindow, from: nil)))
    }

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
