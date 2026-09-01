import AppKit
import Foundation
import Observation

extension URL {
    /// Identity for deduplication (§9.5): symlinks resolved, path standardised.
    /// Two tabs over one path would each journal drafts and each write on ⌘S,
    /// so the second save would silently discard the first tab's edits.
    var canonicalKey: String {
        resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// One ranged replacement. §6.4 applies a batch of them as a *single* undoable
/// action, which a whole-buffer `replaceText` can never be.
public struct TextEdit: Sendable, Equatable {
    public let range: NSRange
    public let replacement: String

    public init(range: NSRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }
}

/// What the bound editor lends the document for §6.4's edits.
///
/// `Document` owns the text and the undo manager (§2.4) but not the view, and
/// two things about a programmatic edit are the view's: the typing undo group
/// it has to break, and the caret it has to put back. One editor serves every
/// tab, so these are installed per bind and cleared on the way out.
@MainActor
public struct EditorHooks {
    public var breakUndoCoalescing: () -> Void = {}
    public var select: (NSRange) -> Void = { _ in }

    public init() {}
}

/// One file — or one untitled buffer. `NSTextStorage` is the single source of
/// truth for text; there is no parallel model string kept in sync (§2.4).
@MainActor
@Observable
public final class Document {
    public let id: UUID
    public private(set) var url: URL?
    public private(set) var encoding: String.Encoding
    public private(set) var lineEndings: LineEndings
    public private(set) var bom: ByteOrderMark
    public private(set) var isDirty: Bool = false

    /// Bumped on every character edit to the storage, whatever made it.
    /// `NSTextStorage` is not observable, so reading `text` registers no
    /// dependency and a view watching it never sees typing. This counter is
    /// the observable edit signal (§2.4) — M1's debounced render and M3's
    /// highlighter ride the same one.
    public private(set) var revision: Int = 0

    @ObservationIgnored public let storage = NSTextStorage()

    /// The storage is wrapped exactly once. Two `NSTextContentStorage`s over
    /// one `NSTextStorage` corrupt typing — verified: with three editors bound
    /// to one document, typing "abcde" stored "edcba", because each content
    /// storage inserts at its own stale index. Editors attach their own layout
    /// manager to this one instead (§2.4).
    @ObservationIgnored let contentStorage = NSTextContentStorage()

    /// Per document, not per editor: one editor serves every tab (§2.4), so a
    /// cache living on the editor would be thrown away on every switch.
    @ObservationIgnored let highlighter = SourceHighlighter()

    /// Undo belongs to the document, not the window (§2.4). Left to the text
    /// view, every tab shares the window's manager and ⌘Z in one tab reverts
    /// another tab's edit invisibly.
    @ObservationIgnored let undoManager = UndoManager()

    @ObservationIgnored private var editObserver: StorageEditObserver?

    /// Installed by whichever editor is showing this document; inert otherwise,
    /// so a background tab and a unit test both still get a working edit.
    @ObservationIgnored public var editorHooks = EditorHooks()

    /// What the file on disk holds, as a length and a hash. `isDirty` is
    /// "differs from what was saved", not "has ever been edited": undo takes a
    /// buffer back to the bytes on disk, and the tab's dot and ⌘W's prompt have
    /// to go back with it (§9.3).
    @ObservationIgnored private var savedLength = 0
    @ObservationIgnored private var savedHash: UInt64 = 0

    public init(id: UUID = UUID(), file: TextFile = TextFile(text: ""), url: URL? = nil) {
        self.id = id
        self.url = url
        self.encoding = file.encoding
        self.lineEndings = file.lineEndings
        self.bom = file.bom
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: file.text)
        contentStorage.textStorage = storage
        recordSavedState()
        // Attached after the initial fill so loading a file is not an edit.
        editObserver = StorageEditObserver(document: self, storage: storage)
    }

    public static func open(_ url: URL) throws -> Document {
        Document(file: try TextFile.read(contentsOf: url), url: url)
    }

    /// §9.3: an external reload replaces the buffer *and* the file's recorded
    /// shape. Re-reading a file that another editor rewrote as CRLF, or with a
    /// BOM added, must carry that forward — otherwise the next ⌘S silently
    /// rewrites every line of it (§3.1).
    ///
    /// §2.4: "a reload costs one undo step rather than thousands". It used to
    /// cost *zero* and leave poison behind — see `replaceText` — so the step is
    /// registered here, restoring the whole previous buffer. That is also what
    /// makes the banner's "Reload and Discard Mine" recoverable: it was the one
    /// unconfirmed gesture in the app that destroyed unsaved text outright.
    public func adopt(_ file: TextFile, undoActionName: String? = "Reload") {
        let previous = snapshot()
        encoding = file.encoding
        lineEndings = file.lineEndings
        bom = file.bom
        replaceText(file.text)      // records the saved state, so this is clean
        if let undoActionName { registerBufferUndo(previous, actionName: undoActionName) }
    }

    public var text: String { storage.string }
    public var isUntitled: Bool { url == nil }

    /// Whether adopting this file would change anything at all — its text or
    /// the shape §3.1 writes it back in. `adopt` is destructive by design
    /// (§2.4: the buffer and the undo stack go together), so §9.3's reload
    /// checks first.
    public func matches(_ file: TextFile) -> Bool {
        file.text == text && file.encoding == encoding
            && file.lineEndings == lineEndings && file.bom == bom
    }

    /// Tab title. Untitled documents are numbered by the workspace.
    public var displayName: String {
        url?.lastPathComponent ?? untitledName
    }

    /// Assigned by `Workspace` when an untitled document is created.
    public var untitledName: String = "Untitled"

    /// Binds one editor's layout manager to this document, detaching it from
    /// whatever it was showing before so a document is never displayed by two
    /// content managers at once.
    func attach(_ layoutManager: NSTextLayoutManager) {
        guard layoutManager.textContentManager !== contentStorage else { return }
        layoutManager.textContentManager?.removeTextLayoutManager(layoutManager)
        contentStorage.addTextLayoutManager(layoutManager)
        contentStorage.primaryTextLayoutManager = layoutManager
    }

    fileprivate func storageDidEdit() {
        revision &+= 1
        isDirty = !matchesSavedState
    }

    private func recordSavedState() {
        savedLength = storage.length
        savedHash = Document.fingerprint(text)
    }

    /// The length is compared first: an ordinary keystroke changes it, so the
    /// hash is only ever computed for a buffer that could actually be back to
    /// where it started (§12).
    private var matchesSavedState: Bool {
        storage.length == savedLength && Document.fingerprint(text) == savedHash
    }

    /// FNV-1a, so the whole buffer is not kept in memory a second time just to
    /// compare against it.
    private nonisolated static func fingerprint(_ text: String) -> UInt64 {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value &*= 0x0000_0100_0000_01B3
        }
        return value
    }

    /// Wholesale buffer replacement — used by an external reload (§9.3).
    /// One `replaceCharacters` inside one undo group, so a reload costs a
    /// single undo step rather than thousands.
    ///
    /// **The undo stack goes with the buffer.** Every entry on it — `applyEdits`'
    /// inverses below, and `NSTextView`'s own typing entries — carries absolute
    /// `NSRange`s into the text being thrown away, and `perform` only rejects a
    /// range past the *end* of the storage, so a stale offset inside the new
    /// text mutates it silently instead of throwing. Verified on HEAD 2d34b11:
    /// one typography fix, then §9.3's silent reload, then one ⌘Z turned
    /// `BRAND NEW CONTENT FROM ANOTHER EDITOR` into
    /// `BRAND NEW CONTENT F"OM ANOTHER EDITOR` — the inverse edit landing at its
    /// old offset in text it had never touched — and left the tab dirty, so the
    /// next ⌘S wrote that to disk. `adopt` re-registers the replacement itself
    /// as one undoable step afterwards, which is what §2.4 asks for; clearing
    /// first is what bounds the memory that step holds to one previous buffer.
    public func replaceText(_ new: String, markingDirty: Bool = false) {
        replaceStorage(with: new)
        isDirty = markingDirty
        // A silent reload makes the buffer the file again; a dirty one leaves
        // the file's own state unknown, so the old baseline is kept.
        if !markingDirty { recordSavedState() }
        undoManager.removeAllActions()
    }

    private func replaceStorage(with new: String) {
        // Before the edit, not after: the highlighter splices its line model
        // from the edits it is told about, and a wholesale replacement leaves
        // nothing of it to splice. Dropped first, the edit that follows is
        // repainted from scratch — including for a tab with no editor bound,
        // which never hears about it at all (§5.2).
        highlighter.invalidate()
        storage.beginEditing()
        storage.replaceCharacters(
            in: NSRange(location: 0, length: storage.length),
            with: new
        )
        storage.endEditing()
    }

    /// Everything a wholesale replacement overwrites — enough to put the
    /// document back exactly as it was, including the shape §3.1 will write it
    /// out in.
    private struct BufferSnapshot {
        let text: String
        let encoding: String.Encoding
        let lineEndings: LineEndings
        let bom: ByteOrderMark
    }

    private func snapshot() -> BufferSnapshot {
        BufferSnapshot(text: text, encoding: encoding, lineEndings: lineEndings, bom: bom)
    }

    /// Registers one undo step that puts the whole buffer back.
    ///
    /// The saved-state baseline is deliberately *not* restored with it: after
    /// undoing a reload the buffer no longer matches the file, and §9.3's dot
    /// means "differs from the file", so it has to light. `replaceStorage`
    /// leaves that to `storageDidEdit`, which recomputes it against the
    /// baseline the reload recorded.
    private func registerBufferUndo(_ snapshot: BufferSnapshot, actionName: String) {
        undoManager.registerUndo(withTarget: self) { document in
            // UndoManager invokes on the thread that registered, which for this
            // app is always the main actor.
            MainActor.assumeIsolated {
                let redo = document.snapshot()
                document.encoding = snapshot.encoding
                document.lineEndings = snapshot.lineEndings
                document.bom = snapshot.bom
                document.replaceStorage(with: snapshot.text)
                // Registered while undoing, so this becomes the redo; it must
                // not go through `replaceText`, which would clear the very
                // stack this is being put on.
                document.registerBufferUndo(redo, actionName: actionName)
            }
        }
        undoManager.setActionName(actionName)
    }

    // MARK: - Ranged edits (§6.4)

    /// Applies ranged edits as a **single undoable action**, and puts the caret
    /// where the caller asks.
    ///
    /// §6.4 requires exactly this and it did not exist: every typography action
    /// went through `replaceText`, which swaps the whole buffer and registers
    /// no undo at all — there was no `registerUndo` anywhere in the package.
    /// Two things followed, both verified on HEAD 7b79214: the change could not
    /// be undone, and ⌘Z after typing then ⌃⌘T raised `NSRangeException`,
    /// because the text view goes on extending its coalesced typing entry and
    /// that entry then pointed past the end of a shortened buffer. Breaking the
    /// coalescing first is what stops the crash; the inverse edits below are
    /// what make the action undoable.
    ///
    /// `wasSelecting` is where the caret was, so undo puts it back: an undo
    /// that leaves the caret at the far end of the document is barely an undo.
    @discardableResult
    public func applyEdits(
        _ edits: [TextEdit], actionName: String,
        selecting: NSRange? = nil, wasSelecting: NSRange? = nil
    ) -> Bool {
        guard !edits.isEmpty else { return false }
        editorHooks.breakUndoCoalescing()
        let inverse = perform(edits)
        guard !inverse.isEmpty else { return false }
        undoManager.registerUndo(withTarget: self) { document in
            // UndoManager invokes on the thread that registered, which for this
            // app is always the main actor.
            MainActor.assumeIsolated {
                document.applyEdits(inverse, actionName: actionName,
                                    selecting: wasSelecting, wasSelecting: selecting)
            }
        }
        undoManager.setActionName(actionName)
        if let selecting { editorHooks.select(selecting) }
        return true
    }

    /// The primitive. **Back to front by offset** so earlier ranges stay valid
    /// as lengths change (§6.4) — `--` → `–` shrinks by one. Returns the edits
    /// that put the buffer back.
    ///
    /// The inverse is measured in the *new* text, which is not the same
    /// coordinate system the forward edits are given in. Applying back to front
    /// lets each forward edit keep its original offset, because only the text
    /// above it has moved; but once every edit has landed, an edit that started
    /// at offset L sits at L plus the length change of every edit *below* it.
    /// Reusing the forward offsets for the inverse therefore undoes at the
    /// wrong place, one shrinking dash at a time: verified in the running app,
    /// where ⌘Z after ⌃⌘T turned `"more" -- again.` into `""ore""———again..`.
    @discardableResult
    func perform(_ edits: [TextEdit]) -> [TextEdit] {
        let ordered = edits
            .filter { $0.range.location >= 0 && $0.range.length >= 0
                      && NSMaxRange($0.range) <= storage.length }
            .sorted { $0.range.location < $1.range.location }
        guard !ordered.isEmpty else { return [] }

        // The originals are read before anything moves, so every forward range
        // still addresses the text it was computed against.
        var inverse: [TextEdit] = []
        var shift = 0
        for edit in ordered {
            let length = (edit.replacement as NSString).length
            inverse.append(TextEdit(
                range: NSRange(location: edit.range.location + shift, length: length),
                replacement: storage.attributedSubstring(from: edit.range).string
            ))
            shift += length - edit.range.length
        }

        storage.beginEditing()
        for edit in ordered.reversed() {
            storage.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        storage.endEditing()
        return inverse
    }

    /// Writes atomically, reproducing the recorded encoding, BOM and line
    /// endings so an unmodified CRLF file round-trips byte-identically (§9.3).
    /// The bytes are produced before anything is written: an encode that fails
    /// must leave the file on disk as it was.
    public func save(to destination: URL? = nil) throws {
        guard let target = destination ?? url else {
            throw CocoaError(.fileNoSuchFile)
        }
        let file = TextFile(
            text: text,
            encoding: encoding,
            lineEndings: lineEndings,
            bom: bom
        )
        try file.encoded().write(to: target, options: .atomic)
        url = target
        recordSavedState()
        isDirty = false
    }

    /// The offered way out when the recorded encoding cannot represent what
    /// the user has typed — UTF-8 can represent anything.
    public func convertToUTF8() {
        encoding = .utf8
        if bom != .utf8 { bom = .none }
    }
}

/// Turns `NSTextStorage.didProcessEditing` into `Document.revision`.
///
/// Kept as a separate `NSObject` rather than making `Document` the storage's
/// delegate: the delegate slot belongs to whoever wants to rewrite attributes
/// mid-edit, and M3's highlighter will want it.
@MainActor
private final class StorageEditObserver: NSObject {
    private weak var document: Document?

    init(document: Document, storage: NSTextStorage) {
        self.document = document
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(storageDidProcessEditing),
            name: NSTextStorage.didProcessEditingNotification,
            object: storage
        )
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// Posted synchronously from whichever edit caused it, which for this
    /// app is always a main-actor one.
    @objc private func storageDidProcessEditing(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters)
        else { return }
        document?.storageDidEdit()
    }
}
