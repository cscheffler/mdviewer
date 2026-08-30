import Foundation
import Observation

/// §9's coordinator: the one place that knows a tab's life on disk.
///
/// `Workspace` owns tabs and `SettingsStore` owns values; neither should also
/// own file watches, draft timers and record resolution. Optional on the
/// workspace so a test can build one with no filesystem behind it.
@MainActor
public final class Persistence {
    public let store: AppStore
    public let records: DocumentRecords
    public let vault = VaultIndex()
    let session: SessionStore
    let drafts: DraftJournal

    private weak var workspace: Workspace?
    private weak var settings: SettingsStore?
    private var watchers: [TabModel.ID: FileWatcher] = [:]

    public init(store: AppStore, probe: FileProbe = .disk) {
        self.store = store
        self.records = DocumentRecords(store: store, probe: probe)
        self.session = SessionStore(store: store)
        self.drafts = DraftJournal(store: store)
        store.prepareDirectories()
    }

    public static func applicationSupport() -> Persistence {
        Persistence(store: .applicationSupport())
    }

    public func attach(workspace: Workspace, settings: SettingsStore) {
        self.workspace = workspace
        self.settings = settings
        workspace.persistence = self
        settings.records = records
        applyVaultRoot()
    }

    // MARK: - §9.4 Vault

    public func applyVaultRoot() {
        let path = settings?.string("app.vaultRoot") ?? ""
        let root = path.isEmpty ? nil : URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        vault.setRoot(root) { [weak self] in
            Task { @MainActor in self?.vaultChanged() }
        }
        vaultChanged()
    }

    private func vaultChanged() {
        guard let workspace else { return }
        for tab in workspace.tabs {
            tab.wikiResolver = vault.resolver(
                relativeTo: tab.document.url?.deletingLastPathComponent())
            tab.scheduleRender(debounce: .zero)
        }
    }

    // MARK: - Tab lifecycle

    /// A tab has appeared. Attach its record, its overrides, its watch and its
    /// wiki resolution.
    public func didOpen(_ tab: TabModel) {
        attachRecord(to: tab)
        tab.wikiResolver = vault.resolver(
            relativeTo: tab.document.url?.deletingLastPathComponent())
        rearmWatch(tab)
        scheduleSessionSave()
    }

    /// §9.2: on open the matched record's path, fingerprint and timestamp are
    /// refreshed — which is what keeps a file that was renamed *and* edited
    /// attached, provided each change is seen once.
    private func attachRecord(to tab: TabModel) {
        guard let url = tab.document.url else { return }     // §9.6: untitled has none
        guard let record = records.adopt(url: url, text: tab.document.text) else { return }
        tab.recordID = record.id
        // The record is the authority on reopening; in-memory overrides only
        // exist for a tab that has not been saved yet.
        tab.settingOverrides = record.overrides
    }

    public func didSave(_ tab: TabModel) {
        guard let url = tab.document.url else { return }
        tab.isDetached = false
        tab.externalChange = nil
        if let id = tab.recordID {
            records.refresh(id, url: url, text: tab.document.text)
            records.setOverrides(tab.settingOverrides, for: id)
        } else {
            // §9.6: first save is where the record is created, adopting the
            // overrides the tab has been holding in memory.
            tab.recordID = records.create(
                url: url, text: tab.document.text, overrides: tab.settingOverrides
            ).id
        }
        // The draft exists to survive a crash with unsaved work; a clean save
        // has none, and leaving it would offer to restore a stale copy of a
        // file that is already correct on disk.
        drafts.discard(tabID: tab.id)
        watchers[tab.id]?.noteOwnWrite()
        rearmWatch(tab)
        scheduleSessionSave()
    }

    public func didClose(_ tab: TabModel) {
        watchers.removeValue(forKey: tab.id)?.stop()
        drafts.discard(tabID: tab.id)
        scheduleSessionSave()
    }

    /// The buffer changed. Journals it if dirty, and drops the draft if an undo
    /// has brought the buffer back to what the file holds.
    public func documentChanged(_ tab: TabModel) {
        if tab.document.isDirty {
            drafts.schedule(Draft(
                tabID: tab.id,
                path: tab.document.url?.path,
                untitledName: tab.document.isUntitled ? tab.document.untitledName : nil,
                text: tab.document.text
            ))
        } else {
            drafts.discard(tabID: tab.id)
        }
        scheduleSessionSave()
    }

    public func overridesChanged(_ tab: TabModel) {
        guard let id = tab.recordID else { return }
        records.setOverrides(tab.settingOverrides, for: id)
    }

    // MARK: - §9.3 External changes

    private func rearmWatch(_ tab: TabModel) {
        watchers.removeValue(forKey: tab.id)?.stop()
        guard let url = tab.document.url else { return }
        let id = tab.id
        watchers[id] = FileWatcher(url: url) { [weak self] event in
            Task { @MainActor in self?.fileChanged(tabID: id, event: event) }
        }
    }

    private func fileChanged(tabID: TabModel.ID, event: FileWatcher.Event) {
        guard let workspace, let tab = workspace.tabs.first(where: { $0.id == tabID }) else { return }
        switch event {
        case .detached:
            tab.isDetached = true
        case .modified:
            tab.isDetached = false
            if tab.document.isDirty {
                // Non-blocking: the reader chooses, and goes on typing meanwhile.
                tab.externalChange = ExternalChange()
            } else {
                reload(tab)
            }
        }
    }

    /// §9.3: a clean buffer reloads silently and keeps its scroll position.
    public func reload(_ tab: TabModel) {
        guard let url = tab.document.url else { return }
        guard let file = try? TextFile.read(contentsOf: url) else {
            tab.isDetached = true
            return
        }
        let line = tab.syncLine
        tab.document.adopt(file)
        tab.externalChange = nil
        tab.syncLine = line
        // §9.2 refreshes the fingerprint after an external reload too, so the
        // copy test's third case stays rare rather than becoming the norm for
        // every file edited elsewhere.
        if let id = tab.recordID {
            records.refresh(id, url: url, text: tab.document.text)
        }
        tab.scheduleRender(debounce: .zero)
    }

    /// §9.3's "Keep mine": the buffer wins, and the banner goes away. The file
    /// on disk is left alone until the reader saves.
    public func keepMine(_ tab: TabModel) {
        tab.externalChange = nil
    }

    // MARK: - Session

    public func scheduleSessionSave() {
        session.save(currentSession())
    }

    func currentSession() -> SessionState {
        guard let workspace else { return SessionState() }
        return SessionState(
            tabs: workspace.tabs.map { tab in
                SessionTab(
                    id: tab.id,
                    path: tab.document.url?.path,
                    syncLine: tab.syncLine,
                    selectedLocation: tab.selectedRange.location,
                    untitledName: tab.document.isUntitled ? tab.document.untitledName : nil
                )
            },
            activeTabID: workspace.activeTabID
        )
    }

    /// Everything that must reach disk before the process ends.
    public func flushOnQuit() {
        session.saveNow(currentSession())
        guard let workspace else { return }
        for tab in workspace.tabs where tab.document.isDirty {
            drafts.writeNow(Draft(
                tabID: tab.id,
                path: tab.document.url?.path,
                untitledName: tab.document.isUntitled ? tab.document.untitledName : nil,
                text: tab.document.text
            ))
        }
        drafts.flushPending()
    }

    // MARK: - Restore

    /// §9.6: drafts are merged into restored tabs **by path before any tab is
    /// created**, so a draft and a session entry for one file never produce two
    /// tabs — which would each journal drafts and each write on ⌘S.
    public func restore(into workspace: Workspace) {
        let state = session.load()
        var pending = drafts.all()
        var restoredAny = false

        for entry in state.tabs {
            // Match a draft by path where there is one, by tab id otherwise —
            // an untitled document has no path to match on (§9.6).
            let index = pending.firstIndex {
                if let path = entry.path, let draftPath = $0.path {
                    return URL(fileURLWithPath: draftPath).canonicalKey
                        == URL(fileURLWithPath: path).canonicalKey
                }
                return $0.tabID == entry.id
            }
            let draft = index.map { pending.remove(at: $0) }
            if let tab = workspace.restoreTab(entry: entry, draft: draft) {
                didOpen(tab)
                restoredAny = true
            }
        }

        // A draft with no session entry still holds unsaved work: the crash may
        // have come before the session was written.
        for draft in pending {
            if let tab = workspace.restoreTab(entry: nil, draft: draft) {
                didOpen(tab)
                restoredAny = true
            }
        }

        if restoredAny, let active = state.activeTabID,
           workspace.tabs.contains(where: { $0.id == active }) {
            workspace.activeTabID = active
        }
    }
}
