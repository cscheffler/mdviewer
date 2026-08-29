import Foundation

/// `application(_:open:)` can fire before the workspace exists, so incoming
/// URLs are queued and drained once it does. Without this, launch either
/// loses the Finder-opened document or buries it behind restored tabs (§9.5).
@MainActor
public final class LaunchInbox {
    public static let shared = LaunchInbox()

    private var pending: [URL] = []
    private weak var workspace: Workspace?

    private init() {}

    public func attach(_ workspace: Workspace) {
        self.workspace = workspace
        guard !pending.isEmpty else { return }
        let queued = pending
        pending.removeAll()
        deliver(queued, to: workspace)
    }

    public func receive(_ urls: [URL]) {
        guard let workspace else {
            pending.append(contentsOf: urls)
            return
        }
        deliver(urls, to: workspace)
    }

    /// Both paths end here: a document that arrives while the app is in the
    /// background must still surface, and a queued one drained at launch is no
    /// different (§9.5).
    private func deliver(_ urls: [URL], to workspace: Workspace) {
        workspace.open(urls)
        MainWindow.present()
    }
}
