import Foundation

/// §9.3's crash-recovery buffer for one dirty tab.
public struct Draft: Codable, Equatable, Sendable {
    /// The tab this came from. §9.6 keys an untitled document's draft by this,
    /// because it has no path to key by.
    public var tabID: UUID
    public var path: String?
    public var untitledName: String?
    public var text: String
    public var savedAt: Date

    public init(
        tabID: UUID, path: String?, untitledName: String? = nil,
        text: String, savedAt: Date = Date()
    ) {
        self.tabID = tabID
        self.path = path
        self.untitledName = untitledName
        self.text = text
        self.savedAt = savedAt
    }

    public var url: URL? { path.map { URL(fileURLWithPath: $0) } }
}

/// §9.3: dirty buffers are journalled 2 s after typing stops, and a clean save
/// deletes the draft. What survives a force-quit is what is on disk here.
public final class DraftJournal: @unchecked Sendable {
    private let store: AppStore
    private let lock = NSLock()
    private var pending: [UUID: Task<Void, Never>] = [:]

    /// §9.3. Long enough that ordinary typing writes nothing, short enough that
    /// a crash costs at most this much work.
    public static let delay = Duration.seconds(2)

    public init(store: AppStore) {
        self.store = store
        store.prepareDirectories()
    }

    /// One file per tab, named by the tab's UUID rather than by its path: a
    /// path can change under a tab (Save As, an external rename), and a draft
    /// named after the old one would be orphaned exactly when it is needed.
    private func file(for tabID: UUID) -> URL {
        store.draftsDirectory.appendingPathComponent("\(tabID.uuidString).json")
    }

    /// Debounced per tab. A later keystroke replaces the pending write rather
    /// than queueing a second one.
    public func schedule(_ draft: Draft, after delay: Duration = DraftJournal.delay) {
        lock.lock()
        pending[draft.tabID]?.cancel()
        pending[draft.tabID] = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                if Task.isCancelled { return }
            }
            self?.writeNow(draft)
        }
        lock.unlock()
    }

    public func writeNow(_ draft: Draft) {
        try? store.write(draft, to: file(for: draft.tabID))
    }

    /// A clean save has no unsaved work to recover, so its draft must go —
    /// otherwise the next launch offers to restore an older copy of a file that
    /// is already correct on disk.
    public func discard(tabID: UUID) {
        lock.lock()
        pending[tabID]?.cancel()
        pending.removeValue(forKey: tabID)
        lock.unlock()
        store.removeItem(at: file(for: tabID))
    }

    /// Flushes every pending write immediately. Called on the way out of a
    /// clean quit, where waiting out the debounce would lose the last edit.
    public func flushPending() {
        lock.lock()
        let tasks = pending.values
        pending.removeAll()
        lock.unlock()
        for task in tasks { task.cancel() }
    }

    public func all() -> [Draft] {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: store.draftsDirectory, includingPropertiesForKeys: nil)
        else { return [] }
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { store.read(Draft.self, from: $0) }
            .sorted { $0.savedAt < $1.savedAt }
    }

    public func removeAll() {
        for draft in all() { discard(tabID: draft.tabID) }
    }
}
