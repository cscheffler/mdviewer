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
    /// Bumped by every write and every discard, so a debounced write that has
    /// already woken up can tell it has been superseded.
    private var generation: [UUID: Int] = [:]

    /// §9.3. Long enough that ordinary typing writes nothing, short enough that
    /// a crash costs at most this much work.
    public static let defaultDelay = Duration.seconds(2)

    /// This journal's debounce. Injectable because §9.3's "a force-quit loses
    /// nothing" is carried by this timer and nothing else, and a test that
    /// waits 2 s per assertion ends up testing `writeNow` instead (§13).
    let delay: Duration

    public init(store: AppStore, delay: Duration = DraftJournal.defaultDelay) {
        self.store = store
        self.delay = delay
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
    public func schedule(_ draft: Draft, after delay: Duration? = nil) {
        let delay = delay ?? self.delay
        lock.lock()
        pending[draft.tabID]?.cancel()
        let token = bumpLocked(draft.tabID)
        pending[draft.tabID] = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                if Task.isCancelled { return }
            }
            self?.write(draft, ifCurrent: token)
        }
        lock.unlock()
    }

    /// Cancellation and the write have to be one critical section. Checking
    /// `Task.isCancelled` and then writing outside the lock left a draft behind
    /// a clean save whenever `discard` landed in between — 93 to 162 of 200
    /// trials at matched timing.
    private func write(_ draft: Draft, ifCurrent token: Int) {
        lock.lock(); defer { lock.unlock() }
        guard generation[draft.tabID] == token else { return }
        try? store.write(draft, to: file(for: draft.tabID))
    }

    public func writeNow(_ draft: Draft) {
        lock.lock(); defer { lock.unlock() }
        _ = bumpLocked(draft.tabID)
        try? store.write(draft, to: file(for: draft.tabID))
    }

    /// A clean save has no unsaved work to recover, so its draft must go —
    /// otherwise the next launch offers to restore an older copy of a file that
    /// is already correct on disk.
    public func discard(tabID: UUID) {
        lock.lock(); defer { lock.unlock() }
        pending.removeValue(forKey: tabID)?.cancel()
        _ = bumpLocked(tabID)
        store.removeItem(at: file(for: tabID))
    }

    /// Drops the debounced writes without performing them. Called at the end of
    /// `Persistence.flushOnQuit`, which has just written every dirty tab's
    /// *current* text: what is still queued is an older snapshot of the same
    /// buffer, so writing it would undo the flush rather than complete it.
    public func cancelPending() {
        lock.lock()
        let tasks = pending.values
        for tabID in pending.keys { _ = bumpLocked(tabID) }
        pending.removeAll()
        lock.unlock()
        for task in tasks { task.cancel() }
    }

    /// Called with the lock held.
    private func bumpLocked(_ tabID: UUID) -> Int {
        let next = (generation[tabID] ?? 0) + 1
        generation[tabID] = next
        return next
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
