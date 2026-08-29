import AppKit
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
        workspace.open(queued)
    }

    public func receive(_ urls: [URL]) {
        guard let workspace else {
            pending.append(contentsOf: urls)
            return
        }
        workspace.open(urls)
        NSApp.activate()
        NSApp.windows.first?.makeKeyAndOrderFront(nil)
    }
}
