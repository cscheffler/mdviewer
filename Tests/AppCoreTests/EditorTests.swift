import AppKit
import Foundation
import Testing
@testable import AppCore

@MainActor
private func type(_ text: String, into textView: NSTextView) {
    for character in text {
        textView.insertText(
            String(character),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }
}

/// An editor inside a real window, which is the only place first-responder
/// status means anything.
@MainActor
private final class FocusHarness {
    let tab = TabModel(document: Document(file: TextFile(text: "# hello\n")))
    let editor: Editor
    let coordinator: SourceEditor.Coordinator
    let window: NSWindow

    init() {
        editor = Editor(document: tab.document)
        coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                          styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView?.addSubview(editor.scrollView)
        editor.scrollView.frame = window.contentView?.bounds ?? .zero
    }
}

@MainActor
@Suite("Document editing and the editor binding")
struct EditorTests {
    /// SPEC 2.4: `NSTextStorage` is not observable, so an edit signal has to
    /// come from somewhere. Everything that watches the text rides this.
    @Test("Every storage edit bumps the revision and marks the document dirty")
    func editsBumpRevision() {
        let document = Document(file: TextFile(text: "start"))
        #expect(document.revision == 0)
        #expect(!document.isDirty)

        document.storage.append(NSAttributedString(string: "!"))

        #expect(document.text == "start!")
        #expect(document.revision == 1)
        #expect(document.isDirty)
    }

    @Test("Saving clears the dirty flag without touching the revision")
    func savingClearsDirty() throws {
        let document = Document()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }

        document.storage.append(NSAttributedString(string: "hello\n"))
        try document.save(to: url)

        #expect(!document.isDirty)
        #expect(document.revision == 1)
    }

    /// SPEC 2.4: one content manager per document. Two of them over one
    /// `NSTextStorage` insert typed characters at a stale index — "abcde"
    /// arrives as "edcba".
    @Test("Binding an editor detaches it from the document it was showing")
    func attachingDetachesPrevious() {
        let first = Document()
        let second = Document()
        let editor = Editor(document: first)

        #expect(first.contentStorage.textLayoutManagers.count == 1)

        editor.bind(to: second, selection: NSRange(location: 0, length: 0))

        #expect(first.contentStorage.textLayoutManagers.isEmpty)
        #expect(second.contentStorage.textLayoutManagers.count == 1)
    }

    @Test("Typing into a rebound editor lands in the right document, in order")
    func typingSurvivesRebinding() {
        let first = Document()
        let second = Document()
        let editor = Editor(document: first)

        type("abcde", into: editor.textView)
        #expect(first.text == "abcde")

        editor.bind(to: second, selection: editor.textView.selectedRange())
        type("xyz", into: editor.textView)

        #expect(second.text == "xyz")
        #expect(first.text == "abcde")
    }

    /// SPEC 2.4: one editor serves every tab, so a rebind has to be visible.
    /// Re-parenting the layout manager changes what the view *reads* but
    /// invalidates nothing it has already drawn — no content-change
    /// notification is posted — so the pane went on showing the previous tab's
    /// text. The frame height is the observable proxy.
    ///
    /// Nothing here may force layout after the bind: `layoutSubtreeIfNeeded()`
    /// performs exactly the work the bind is supposed to have done, so a test
    /// that calls it passes with `bind`'s viewport layout deleted.
    @Test("Rebinding lays the new document out instead of keeping the old one drawn")
    func rebindingRelaysOut() {
        let short = Document(file: TextFile(text: "one line"))
        let long = Document(
            file: TextFile(text: (1...400).map { "line \($0)" }.joined(separator: "\n"))
        )
        let editor = Editor(document: short)
        editor.scrollView.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
        editor.textView.layoutSubtreeIfNeeded()
        let before = editor.textView.frame.height

        editor.bind(to: long, selection: NSRange(location: 0, length: 0))

        #expect(editor.textView.frame.height > before * 2,
                "400 lines must lay out on the bind itself, not the one line drawn before")
    }

    /// SPEC 5: `usesFindBar` puts the bar in the scroll view, but nothing ever
    /// sent it an action — SwiftUI contributes no Find menu — so ⌘F was dead
    /// and a 10,000-line document had no way to be searched. The menu item's
    /// only contract with the text view is the action's raw value in its tag,
    /// carried down the responder chain.
    @Test("Find opens the source pane's find bar")
    func findOpensTheFindBar() {
        let editor = Editor(document: Document(file: TextFile(text: "alpha beta gamma\n")))
        #expect(!editor.scrollView.isFindBarVisible)

        let handled = editor.textView.tryToPerform(
            #selector(NSResponder.performTextFinderAction(_:)),
            with: FindCommands.sender(for: .showFindInterface)
        )

        #expect(handled, "nothing in the responder chain answered ⌘F")
        #expect(editor.scrollView.isFindBarVisible)
    }

    /// SPEC 7.2: a view-mode switch changes the `_ConditionalContent` branch in
    /// `DocumentPane`, so SwiftUI tears the text view down and builds another —
    /// and the new one starts at the top. Verified in the running app, in both
    /// directions: the source pane snapped to the `---` of the front matter
    /// while the preview held Section 4, and the two stayed disagreeing until
    /// one of them was scrolled. Synchronised scrolling is the brief's headline
    /// promise, and View ▸ Rendered Only is a one-keystroke control.
    @Test("A source pane built fresh comes back to the line it was left on")
    func aRebuiltEditorRestoresItsLine() {
        let text = (1...400).map { "Line \($0) of the document." }.joined(separator: "\n") + "\n"
        let tab = TabModel(document: Document(file: TextFile(text: text)))
        tab.syncLine = 120

        // What `makeNSView` does, in a window so the layout is real.
        let editor = Editor(document: tab.document)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView?.addSubview(editor.scrollView)
        editor.scrollView.frame = window.contentView?.bounds ?? .zero
        editor.textView.layoutSubtreeIfNeeded()

        let coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)
        coordinator.show(tab)                       // what `updateNSView` does

        let landed = editor.sourceLineAtTop ?? 1
        #expect(abs(landed - 120) < 3, "the rebuilt pane came back on line \(landed)")
    }

    /// SPEC 11, and SPEC 1's definition of done: "⌘N, type, ⌘S". That sequence
    /// produced nothing. The only `makeFirstResponder` in the app was inside
    /// `focusOtherPane` (⌥⌘\), so at launch the window itself held focus,
    /// every keystroke went nowhere, and there was no caret to say why.
    @Test("The editor takes the keyboard when nothing in the window holds it")
    func editorTakesFocusWhenIdle() {
        let harness = FocusHarness()
        #expect(harness.window.firstResponder === harness.window, "the launch state")

        harness.coordinator.takeFocusIfIdle(harness.editor.scrollView, tab: harness.tab)

        #expect(harness.window.firstResponder === harness.editor.textView,
                "typing would go nowhere")
    }

    /// The other half of the rule: the reader's choice of pane is theirs.
    /// ⌥⌘\ puts focus in the preview, and the next SwiftUI update must not
    /// take it straight back.
    @Test("Focus already given to something else is left alone")
    func focusIsNotStolen() {
        let harness = FocusHarness()
        let elsewhere = NSTextField(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        harness.window.contentView?.addSubview(elsewhere)
        harness.window.makeFirstResponder(elsewhere)

        harness.coordinator.takeFocusIfIdle(harness.editor.scrollView, tab: harness.tab)

        #expect(harness.window.firstResponder !== harness.editor.textView,
                "the pane the reader chose lost the keyboard")
    }

    /// ⌘N is the case the window-state rule cannot cover: pressed with the
    /// preview in front, something *does* hold focus — the web view — and the
    /// new document still has to be the thing you can type into.
    @Test("A document made by ⌘N takes the keyboard from whatever had it")
    func newDocumentClaimsFocus() {
        let harness = FocusHarness()
        let elsewhere = NSTextField(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        harness.window.contentView?.addSubview(elsewhere)
        harness.window.makeFirstResponder(elsewhere)
        // What `Workspace.newDocument` marks the tab with.
        harness.tab.wantsEditorFocus = true

        harness.coordinator.takeFocusIfIdle(harness.editor.scrollView, tab: harness.tab)

        #expect(harness.window.firstResponder === harness.editor.textView)
        #expect(harness.tab.wantsEditorFocus == false, "the request must be consumed once")
    }

    @Test("⌘N marks the new document as wanting the keyboard")
    func newDocumentAsksForFocus() {
        let workspace = Workspace()
        #expect(workspace.newDocument().wantsEditorFocus,
                "nothing tells the editor this document was made to be typed into")
    }

    /// SPEC 2.4: undo belongs to the document. Shared with the window, ⌘Z in
    /// one tab reverts another tab's edit invisibly.
    @Test("Undo is per document, not per window")
    func undoIsPerDocument() {
        let first = Document(file: TextFile(text: "first"))
        let second = Document(file: TextFile(text: "second"))
        #expect(first.undoManager !== second.undoManager)

        let editor = Editor(document: first)
        let coordinator = SourceEditor.Coordinator(tab: TabModel(document: first))
        editor.textView.delegate = coordinator
        #expect(coordinator.undoManager(for: editor.textView) === first.undoManager)

        editor.textView.setSelectedRange(NSRange(location: first.storage.length, length: 0))
        type("!", into: editor.textView)
        #expect(first.text == "first!")

        first.undoManager.undo()
        #expect(first.text == "first")
        #expect(second.text == "second")
    }

    /// SPEC 9.3: the dot means "differs from the file", not "has been edited".
    /// As a one-way flag it stayed lit after every change had been undone, so a
    /// buffer identical to the file on disk kept its dot and ⌘W went on warning
    /// about changes that no longer existed.
    @Test("Undoing every edit clears the dirty flag; saving moves the baseline")
    func dirtyFlagFollowsTheSavedState() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        try "hello\n".write(to: url, atomically: true, encoding: .utf8)

        let document = try Document.open(url)
        let tab = TabModel(document: document)
        let editor = Editor(document: document)
        let coordinator = SourceEditor.Coordinator(tab: tab)
        editor.textView.delegate = coordinator
        editor.textView.setSelectedRange(NSRange(location: document.storage.length, length: 0))

        type("world", into: editor.textView)
        #expect(document.isDirty)

        while document.undoManager.canUndo { document.undoManager.undo() }
        #expect(document.text == "hello\n")
        #expect(!document.isDirty, "a buffer identical to the file is not dirty")

        // The baseline is the file, so it moves when the file does: undoing
        // past a save leaves the buffer differing from what is now on disk.
        type("!", into: editor.textView)
        try document.save()
        #expect(!document.isDirty)
        document.undoManager.undo()
        #expect(document.text == "hello\n")
        #expect(document.isDirty)
    }

    /// SPEC 5 / 11: `TextFile` decodes to a plain `String`, so the storage
    /// arrives with no attributes at all — and text carrying no
    /// `.foregroundColor` draws black, which measured 1.26:1 against the dark
    /// appearance's `textBackgroundColor`. The base attributes are the
    /// editor's, stamped on per bind because one editor serves every tab.
    @Test("Every character carries the base attributes, bound or typed")
    func baseAttributesReachEveryDocument() {
        // More lines than the highlighter paints synchronously: with no window
        // there is no viewport, so everything past the first line is left to
        // the settle pass (§5.2) and only the floor covers it in the meantime.
        let first = Document(
            file: TextFile(text: "already here\n" + (1...50).map { "line \($0)\n" }.joined())
        )
        let editor = Editor(document: first)

        var covered = 0
        first.storage.enumerateAttribute(
            .foregroundColor, in: NSRange(location: 0, length: first.storage.length)
        ) { value, range, _ in
            #expect(value as? NSColor == NSColor.textColor)
            covered += range.length
        }
        #expect(covered == first.storage.length, "no character may be left uncoloured")

        // A colour set on the view alone would reach only whichever document
        // happened to be bound at the time (§2.4).
        let second = Document(file: TextFile(text: "second document"))
        editor.bind(to: second, selection: NSRange(location: 0, length: 0))
        #expect(second.storage.attribute(.foregroundColor, at: 0, effectiveRange: nil)
                as? NSColor == NSColor.textColor)

        // …and so does a character typed after the rebind.
        editor.textView.setSelectedRange(NSRange(location: second.storage.length, length: 0))
        type("!", into: editor.textView)
        #expect(second.storage.attribute(.foregroundColor,
                                         at: second.storage.length - 1,
                                         effectiveRange: nil) as? NSColor == NSColor.textColor)

        // A real viewport paints only the lines it can see (§5.2), and the
        // rest are the settle pass's — which has not run yet. Under them there
        // is nothing but the floor.
        let long = Document(file: TextFile(text: (1...500).map { "line \($0)\n" }.joined()))
        editor.scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 120)
        editor.textView.layoutSubtreeIfNeeded()
        editor.bind(to: long, selection: NSRange(location: 0, length: 0))

        var attributed = 0
        long.storage.enumerateAttributes(
            in: NSRange(location: 0, length: long.storage.length)
        ) { attributes, range, _ in
            guard attributes[.foregroundColor] != nil, attributes[.font] != nil else { return }
            attributed += range.length
        }
        #expect(attributed == long.storage.length,
                "no character may be left in unattributed 12-point Helvetica")

        // Stamping attributes is not an edit: it must not dirty the document.
        #expect(!first.isDirty)
        #expect(first.revision == 0)
    }

    /// SPEC 5 / 13: a paste from a rich-text source leaves only characters —
    /// no fonts, no sizes, no colours — in the storage.
    @Test("Pasting styled, smart-quoted text leaves only characters")
    func pasteDropsStyling() throws {
        let document = Document()
        let editor = Editor(document: document)
        let source = "he said “hello” — really"

        let styled = NSAttributedString(string: source, attributes: [
            .font: NSFont.boldSystemFont(ofSize: 24),
            .foregroundColor: NSColor.red,
        ])
        let rtf = try #require(
            styled.rtf(from: NSRange(location: 0, length: styled.length),
                       documentAttributes: [:])
        )

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("mdviewer.tests"))
        pasteboard.clearContents()
        pasteboard.setData(rtf, forType: .rtf)
        pasteboard.setString(source, forType: .string)

        #expect(editor.textView.readSelection(from: pasteboard))
        #expect(document.text == source)

        let editorFont = editor.textView.font
        document.storage.enumerateAttributes(
            in: NSRange(location: 0, length: document.storage.length)
        ) { attributes, _, _ in
            #expect(attributes[.foregroundColor] as? NSColor != NSColor.red)
            if let font = attributes[.font] as? NSFont {
                #expect(font == editorFont)
            }
        }
    }
}
