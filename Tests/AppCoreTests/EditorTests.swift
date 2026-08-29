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
