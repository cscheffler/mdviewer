import Foundation

/// Which documents were mid-render when the process last ended (§9.3).
///
/// A crash in the render path does not merely lose a preview: §9.3 restores the
/// tab that caused it, so the app dies again at the next launch, and again
/// after that. Verified on HEAD 2d34b11 with a 700-deep list — the app died,
/// two relaunches died re-rendering the same tab, and another tab's unsaved
/// draft sat correctly on disk and completely out of reach, because there was
/// no way into the app to get at it. Recovery meant knowing about
/// `session.json` and deleting it by hand.
///
/// So the render leaves a breadcrumb: the document's key goes in before the
/// pipeline is entered and comes out when the result lands. Anything still
/// there at the next launch was being rendered when the process died, and that
/// tab is restored *without* rendering, with the banner offering to try anyway.
///
/// `Lowering`'s depth cap is what fixes the crash we know about. This is what
/// stops the next one from bricking the app.
@MainActor
final class RenderBreadcrumb {
    private let store: AppStore
    private var rendering: Set<String> = []

    init(store: AppStore) { self.store = store }

    /// How a tab is named on disk. The path where there is one — it is what
    /// survives a relaunch — and the tab id for an untitled buffer, which is
    /// also how `drafts/` names it (§9.3).
    static func key(for tab: TabModel) -> String {
        tab.document.url.map { "path:\($0.canonicalKey)" } ?? "tab:\(tab.id.uuidString)"
    }

    /// What the last run left behind. Read once, at restore.
    func suspects() -> Set<String> {
        Set(store.read([String].self, from: store.renderingFile) ?? [])
    }

    func forget() {
        rendering.removeAll()
        store.removeItem(at: store.renderingFile)
    }

    /// A render is about to start. Written synchronously, and it has to be: the
    /// whole point is that it is on disk before the thing that may not return.
    func begin(_ key: String) {
        guard rendering.insert(key).inserted else { return }
        flush()
    }

    /// It came back. Several tabs render at once at launch, so this is a set
    /// rather than a single path — a crash while three are in flight cannot
    /// tell which of the three did it, and suspending all three is the safe
    /// reading.
    func end(_ key: String) {
        guard rendering.remove(key) != nil else { return }
        flush()
    }

    private func flush() {
        if rendering.isEmpty {
            store.removeItem(at: store.renderingFile)
        } else {
            try? store.write(rendering.sorted(), to: store.renderingFile)
        }
    }
}
