import Foundation

/// §9.3: tab order and selection persist across launches, and §7.2's line is
/// what a pane is restored to — not a pixel offset, which means a different
/// place once TextKit 2 has laid more of the document out.
public struct SessionTab: Codable, Equatable, Sendable {
    public var id: UUID
    public var path: String?
    public var syncLine: Double
    public var selectedLocation: Int
    public var untitledName: String?

    public init(
        id: UUID, path: String?, syncLine: Double,
        selectedLocation: Int, untitledName: String? = nil
    ) {
        self.id = id
        self.path = path
        self.syncLine = syncLine
        self.selectedLocation = selectedLocation
        self.untitledName = untitledName
    }

    public var url: URL? { path.map { URL(fileURLWithPath: $0) } }
}

public struct SessionState: Codable, Equatable, Sendable {
    public var tabs: [SessionTab]
    public var activeTabID: UUID?

    public init(tabs: [SessionTab] = [], activeTabID: UUID? = nil) {
        self.tabs = tabs
        self.activeTabID = activeTabID
    }
}

public final class SessionStore: @unchecked Sendable {
    private let store: AppStore
    private let lock = NSLock()
    private var writeTask: Task<Void, Never>?

    /// The session changes on every scroll, and §12's budget has no room for a
    /// JSON write per frame.
    public static let defaultDelay = Duration.seconds(1)

    /// Injectable so a test can assert that something *scheduled* a save
    /// without waiting a second per assertion (§13).
    let delay: Duration

    public init(store: AppStore, delay: Duration = SessionStore.defaultDelay) {
        self.store = store
        self.delay = delay
    }

    public func load() -> SessionState {
        store.read(SessionState.self, from: store.sessionFile) ?? SessionState()
    }

    /// Debounced, so a burst of scrolling costs one write.
    public func save(_ state: SessionState, after delay: Duration? = nil) {
        let delay = delay ?? self.delay
        lock.lock()
        writeTask?.cancel()
        writeTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                if Task.isCancelled { return }
            }
            self?.saveNow(state)
        }
        lock.unlock()
    }

    public func saveNow(_ state: SessionState) {
        try? store.write(state, to: store.sessionFile)
    }

    public func clear() { store.removeItem(at: store.sessionFile) }
}
