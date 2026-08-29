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
    public private(set) var lineEnding: LineEnding
    public private(set) var hasBOM: Bool
    public private(set) var isDirty: Bool = false

    @ObservationIgnored public let storage = NSTextStorage()

    public init(id: UUID = UUID(), file: TextFile = TextFile(text: ""), url: URL? = nil) {
        self.id = id
        self.url = url
        self.encoding = file.encoding
        self.lineEnding = file.lineEnding
        self.hasBOM = file.hasBOM
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: file.text)
    }

    public static func open(_ url: URL) throws -> Document {
        Document(file: try TextFile.read(contentsOf: url), url: url)
    }

    public var text: String { storage.string }
    public var isUntitled: Bool { url == nil }

    /// Tab title. Untitled documents are numbered by the workspace.
    public var displayName: String {
        url?.lastPathComponent ?? untitledName
    }

    /// Assigned by `Workspace` when an untitled document is created.
    public var untitledName: String = "Untitled"

    public func noteEdited() {
        isDirty = true
    }

    /// Wholesale buffer replacement — used by an external reload (§9.3).
    /// One `replaceCharacters` inside one undo group, so a reload costs a
    /// single undo step rather than thousands.
    public func replaceText(_ new: String, markingDirty: Bool = false) {
        storage.beginEditing()
        storage.replaceCharacters(
            in: NSRange(location: 0, length: storage.length),
            with: new
        )
        storage.endEditing()
        isDirty = markingDirty
    }

    /// Writes atomically, reproducing the recorded encoding, BOM and line
    /// endings so an unmodified CRLF file round-trips byte-identically (§9.3).
    public func save(to destination: URL? = nil) throws {
        guard let target = destination ?? url else {
            throw CocoaError(.fileNoSuchFile)
        }
        let file = TextFile(
            text: text,
            encoding: encoding,
            lineEnding: lineEnding,
            hasBOM: hasBOM
        )
        try file.encoded().write(to: target, options: .atomic)
        url = target
        isDirty = false
    }
}
