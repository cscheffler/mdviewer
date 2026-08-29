import Foundation
import Observation

/// The single window's state (§2.4). Owns the tab array and every route by
/// which a document enters the app (§9.5).
@MainActor
@Observable
public final class Workspace {
    public private(set) var tabs: [TabModel] = []
    public var activeTabID: TabModel.ID?
    public private(set) var lastError: String?

    public init() {}

    public var activeTab: TabModel? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }
    }

    public var isEmpty: Bool { tabs.isEmpty }

    // MARK: - Opening

    /// Finds an open tab for a path, comparing canonical (symlink-resolved)
    /// paths so `/tmp/x.md` and `/private/tmp/x.md` are one document.
    public func existingTab(for url: URL) -> TabModel? {
        let key = url.canonicalKey
        return tabs.first { $0.document.url?.canonicalKey == key }
    }

    /// Opening an already-open file focuses its tab rather than duplicating it.
    /// Deduplication is required, not a nicety (§9.5).
    @discardableResult
    public func open(_ url: URL) -> TabModel? {
        if let existing = existingTab(for: url) {
            activeTabID = existing.id
            return existing
        }
        do {
            let tab = TabModel(document: try Document.open(url))
            append(tab, activate: true)
            return tab
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Finder can hand over several files at once. They open in the order
    /// given, with the first becoming active (§9.5).
    public func open(_ urls: [URL]) {
        var first: TabModel?
        for url in urls {
            if let tab = open(url), first == nil { first = tab }
        }
        if let first { activeTabID = first.id }
    }

    // MARK: - Creating

    @discardableResult
    public func newDocument() -> TabModel {
        let document = Document()
        document.untitledName = nextUntitledName()
        let tab = TabModel(document: document)
        append(tab, activate: true)
        return tab
    }

    /// "Untitled", then "Untitled 2", … skipping names already in use.
    func nextUntitledName() -> String {
        let taken = Set(tabs.compactMap { $0.document.isUntitled ? $0.document.untitledName : nil })
        if !taken.contains("Untitled") { return "Untitled" }
        var n = 2
        while taken.contains("Untitled \(n)") { n += 1 }
        return "Untitled \(n)"
    }

    private func append(_ tab: TabModel, activate: Bool) {
        tabs.append(tab)
        if activate { activeTabID = tab.id }
    }

    // MARK: - Closing

    /// Closing the last tab empties the window rather than closing it — one
    /// window holds all session state (§9.6).
    public func close(_ tab: TabModel) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: index)
        guard activeTabID == tab.id else { return }
        activeTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
    }

    /// An untitled document that is still empty and unedited closes silently;
    /// anything else is dirty and must prompt (§9.6).
    public func needsSavePrompt(_ tab: TabModel) -> Bool {
        if tab.document.isUntitled && tab.document.text.isEmpty && !tab.document.isDirty {
            return false
        }
        return tab.document.isDirty
    }

    // MARK: - Saving

    /// Save As onto a path already open in another tab would break the
    /// one-tab-per-path invariant, so it is refused (§9.6).
    public func tabBlockingSaveAs(of tab: TabModel, to url: URL) -> TabModel? {
        guard let clash = existingTab(for: url), clash.id != tab.id else { return nil }
        return clash
    }

    public func save(_ tab: TabModel, to destination: URL? = nil) -> Bool {
        if let destination, let clash = tabBlockingSaveAs(of: tab, to: destination) {
            lastError = "“\(url: destination)” is already open in the tab “\(clash.title)”."
            return false
        }
        do {
            try tab.document.save(to: destination)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    public func clearError() { lastError = nil }

    // MARK: - Tab navigation

    public func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeTabID = tabs[index].id
    }

    public func cycleTab(by offset: Int) {
        guard !tabs.isEmpty,
              let current = tabs.firstIndex(where: { $0.id == activeTabID })
        else { return }
        let next = (current + offset + tabs.count) % tabs.count
        activeTabID = tabs[next].id
    }

    public func move(from source: Int, to destination: Int) {
        guard tabs.indices.contains(source),
              destination >= 0, destination <= tabs.count
        else { return }
        let tab = tabs.remove(at: source)
        tabs.insert(tab, at: destination > source ? destination - 1 : destination)
    }
}

private extension String.StringInterpolation {
    mutating func appendInterpolation(url: URL) {
        appendLiteral(url.lastPathComponent)
    }
}
