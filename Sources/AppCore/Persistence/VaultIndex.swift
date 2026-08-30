import Foundation

/// §9.4: an index of `*.md` filenames beneath a configurable root, and the
/// resolution rule `[[Target]]` uses.
///
/// The watch is **FSEvents**, not `DispatchSource`: §9.3's per-file descriptor
/// approach does not scale to a whole tree, and it has the same rename
/// blindness — a descriptor follows an inode, so a renamed file inside the
/// vault would go unnoticed while a stale name stayed in the index.
public final class VaultIndex: @unchecked Sendable {
    /// Every indexed file, by lowercased stem, so both the exact and the
    /// case-insensitive passes are one lookup.
    private var byStem: [String: [URL]] = [:]
    private var files: [URL] = []
    private var root: URL?
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "mdviewer.vault")
    private var onChange: (@Sendable () -> Void)?

    public init() {}

    deinit { stopWatching() }

    public var vaultRoot: URL? {
        lock.lock(); defer { lock.unlock() }
        return root
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return files.count
    }

    /// Points the index at a root and scans it. A nil root leaves every
    /// wiki-link to §9.4's fallback: resolution against the document's own
    /// directory.
    public func setRoot(_ url: URL?, onChange: (@Sendable () -> Void)? = nil) {
        stopWatching()
        lock.lock()
        root = url
        self.onChange = onChange
        lock.unlock()
        rescan()
        if url != nil { startWatching() }
    }

    public func rescan() {
        guard let root = vaultRoot else {
            lock.lock(); files = []; byStem = [:]; lock.unlock()
            return
        }
        var found: [URL] = []
        let manager = FileManager.default
        if let walker = manager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            for case let url as URL in walker where Self.extensions.contains(url.pathExtension.lowercased()) {
                found.append(url)
            }
        }
        // Sorted, because the directory enumerator's order is not stable: with
        // two files sharing a stem, `[[report]]` otherwise resolved to whichever
        // one the walk happened to reach first, and could answer differently on
        // the next launch. M6 only asks whether a target resolves, but M7's
        // export and click-through consume the URL.
        found.sort { $0.path < $1.path }
        var index: [String: [URL]] = [:]
        for url in found {
            index[url.deletingPathExtension().lastPathComponent.lowercased(), default: []].append(url)
        }
        lock.lock()
        files = found
        byStem = index
        lock.unlock()
    }

    /// The same set §9.5's `UTImportedTypeDeclarations` claims.
    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]

    // MARK: - §9.4 Resolution

    /// §9.4's order: exact stem match, then case-insensitive, then a unique
    /// suffix path match — the first two restricted to the files a
    /// path-qualified target actually names. `relativeTo` is §9.4's fallback
    /// for a document outside the vault.
    public func resolve(_ target: String, relativeTo directory: URL? = nil) -> URL? {
        let trimmed = target.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // A target may name a path (`notes/report`) or carry an extension.
        let stem = URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent

        lock.lock()
        let candidates = byStem[stem.lowercased()] ?? []
        let all = files
        lock.unlock()

        // A path-qualified target names more than a stem, so the stem passes
        // run over the files that path actually names: `[[current/report]]`
        // must not be answered by `archive/report.md` merely because the two
        // share a last component.
        let qualified = trimmed.contains("/")
        let pool = qualified ? candidates.filter { Self.path($0, endsWith: trimmed) } : candidates

        // 1. Exact stem match.
        if let exact = pool.first(where: {
            $0.deletingPathExtension().lastPathComponent == stem
        }) {
            return exact
        }
        // 2. Case-insensitive.
        if let insensitive = pool.first { return insensitive }
        // 3. Unique suffix path match — `[[notes/report]]` against
        //    `…/vault/work/notes/report.md`. This is also the only pass a
        //    dotted stem reaches: `[[notes/report.v2]]` indexes under the stem
        //    `report.v2`, which `deletingPathExtension` never asks for.
        //    Ambiguity resolves to nothing: guessing between two files is worse
        //    than rendering it broken.
        if qualified {
            let suffixed = all.filter { Self.path($0, endsWith: trimmed) }
            if suffixed.count == 1 { return suffixed.first }
        }
        // 4. §9.4's fallback for a file outside the vault.
        if let directory {
            for ext in ["md", "markdown"] {
                let candidate = directory.appendingPathComponent(trimmed).appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
            let literal = directory.appendingPathComponent(trimmed)
            if FileManager.default.fileExists(atPath: literal.path) { return literal }
        }
        return nil
    }

    /// Whether `url` is what a path-qualified target names, with or without the
    /// extension the target left off. Case-insensitive, like pass 2.
    private static func path(_ url: URL, endsWith target: String) -> Bool {
        let needle = "/" + target.lowercased()
        let path = url.path.lowercased()
        return path.hasSuffix(needle)
            || path.hasSuffix(needle + "." + url.pathExtension.lowercased())
    }

    /// A `Sendable` snapshot the render pipeline can carry across actors: the
    /// pipeline is `nonisolated` and must not reach back into this class.
    public func resolver(relativeTo directory: URL?) -> WikiResolver {
        WikiResolver { [weak self] target in
            self?.resolve(target, relativeTo: directory) != nil
        }
    }

    // MARK: - FSEvents

    private func startWatching() {
        guard let root = vaultRoot else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let index = Unmanaged<VaultIndex>.fromOpaque(info).takeUnretainedValue()
            index.rescan()
            index.lock.lock()
            let notify = index.onChange
            index.lock.unlock()
            notify?()
        }
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context,
            [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,                                   // coalesce a burst of writes
            FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            )
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func stopWatching() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

/// Whether a `[[Target]]` names something that exists. A closure rather than
/// the index itself, because `MarkdownPipeline.render` is `nonisolated` and
/// runs off the main actor (§3.6).
public struct WikiResolver: Sendable {
    public let exists: @Sendable (String) -> Bool

    public init(exists: @escaping @Sendable (String) -> Bool) {
        self.exists = exists
    }

    /// The state before M6: nothing resolves, so every wiki-link renders broken.
    public static let none = WikiResolver { _ in false }
}
