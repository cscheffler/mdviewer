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
    public func adopt(_ file: TextFile) {
        encoding = file.encoding
        lineEndings = file.lineEndings
        bom = file.bom
        replaceText(file.text)      // records the saved state, so this is clean
    }

    public var text: String { storage.string }
    public var isUntitled: Bool { url == nil }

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
    public func replaceText(_ new: String, markingDirty: Bool = false) {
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
        isDirty = markingDirty
        // A silent reload makes the buffer the file again; a dirty one leaves
        // the file's own state unknown, so the old baseline is kept.
        if !markingDirty { recordSavedState() }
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
