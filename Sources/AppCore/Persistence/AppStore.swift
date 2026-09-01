import Foundation

/// Where §9 keeps its four files, and the only way they are written.
///
/// Every write is write-temp-then-rename. A crash halfway through a save must
/// leave the previous file intact rather than a truncated one: these files are
/// read at launch, and a corrupt `session.json` would cost the reader every
/// open tab.
public struct AppStore: Sendable {
    public let root: URL

    public var settingsFile: URL { root.appendingPathComponent("settings.json") }
    public var documentsFile: URL { root.appendingPathComponent("documents.json") }
    public var sessionFile: URL { root.appendingPathComponent("session.json") }
    public var draftsDirectory: URL { root.appendingPathComponent("drafts", isDirectory: true) }
    /// §9.3's crash-safe restore breadcrumb — present only while a render is
    /// in flight, so its existence at launch means one did not come back.
    public var renderingFile: URL { root.appendingPathComponent("rendering.json") }

    public init(root: URL) {
        self.root = root
    }

    /// `~/Library/Application Support/MDViewer/`.
    public static func applicationSupport(
        bundleName: String = "MDViewer", using manager: FileManager = .default
    ) -> AppStore {
        let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? manager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return AppStore(root: base.appendingPathComponent(bundleName, isDirectory: true))
    }

    // MARK: - Reading and writing

    public func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.store.decode(type, from: data)
    }

    public func write<T: Encodable>(_ value: T, to url: URL) throws {
        try writeAtomically(JSONEncoder.store.encode(value), to: url)
    }

    /// Write-temp-then-rename, with the temporary file in the *same* directory:
    /// `replaceItemAt` across volumes is a copy, and the atomicity this exists
    /// for is only guaranteed within one filesystem.
    public func writeAtomically(_ data: Data, to url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temporary)
        do {
            // `replaceItemAt` returns nil when the destination did not exist,
            // which is not an error — it is the first write.
            _ = try manager.replaceItemAt(url, withItemAt: temporary)
        } catch {
            // A destination that does not exist yet cannot be replaced on every
            // filesystem; fall back to a plain move rather than losing the write.
            if manager.fileExists(atPath: url.path) { try? manager.removeItem(at: temporary); throw error }
            try manager.moveItem(at: temporary, to: url)
        }
    }

    public func removeItem(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    public func prepareDirectories() {
        try? FileManager.default.createDirectory(at: draftsDirectory,
                                                 withIntermediateDirectories: true)
    }
}

extension JSONEncoder {
    /// Sorted keys so an unchanged store produces an unchanged file — which is
    /// what lets a test assert that nothing was rewritten.
    static let store: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}

extension JSONDecoder {
    static let store: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
