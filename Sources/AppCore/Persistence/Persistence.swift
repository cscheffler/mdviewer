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
    let breadcrumb: RenderBreadcrumb

    private weak var workspace: Workspace?
    private weak var settings: SettingsStore?
    private var watchers: [TabModel.ID: FileWatcher] = [:]

    /// The two debounces are injectable because the paths they guard —
    /// §9.3's draft journal and the session save — are only reachable *through*
    /// them, and a test that has to wait out 2 s per assertion ends up testing
    /// `writeNow` instead (§13).
    public init(
        store: AppStore,
        probe: FileProbe = .disk,
        draftDelay: Duration = DraftJournal.defaultDelay,
        sessionDelay: Duration = SessionStore.defaultDelay
    ) {
        self.store = store
        self.records = DocumentRecords(store: store, probe: probe)
        self.session = SessionStore(store: store, delay: sessionDelay)
        self.drafts = DraftJournal(store: store, delay: draftDelay)
        self.breadcrumb = RenderBreadcrumb(store: store)
        store.prepareDirectories()
    }

    public static func applicationSupport() -> Persistence {
        Persistence(store: .applicationSupport())
    }

    public func attach(workspace: Workspace, settings: SettingsStore) {
        self.workspace = workspace
        self.settings = settings
        workspace.persistence = self
        settings.persistence = self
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
    /// wiki resolution. Called from `Workspace.insert`, the one funnel every
    /// route into the tab array goes through: wiring it per call site instead
    /// left ⌘N without a resolver, so a new note rendered every `[[link]]`
    /// broken for the whole session.
    public func didOpen(_ tab: TabModel) {
        // §9.3's crash-safe restore, wired at the one funnel every tab passes
        // through — the same reason the record and the watch are wired here.
        let key = RenderBreadcrumb.key(for: tab)
        tab.renderBreadcrumb = { [weak self] rendering in
            if rendering { self?.breadcrumb.begin(key) } else { self?.breadcrumb.end(key) }
        }
        attachRecord(to: tab)
        attachResolver(to: tab)
        rearmWatch(tab)
        scheduleSessionSave()
    }

    private func attachResolver(to tab: TabModel) {
        tab.wikiResolver = vault.resolver(
            relativeTo: tab.document.url?.deletingLastPathComponent())
    }

    /// §9.2: on open the matched record's path, fingerprint and timestamp are
    /// refreshed — which is what keeps a file that was renamed *and* edited
    /// attached, provided each change is seen once.
    private func attachRecord(to tab: TabModel) {
        guard let url = tab.document.url else { return }     // §9.6: untitled has none
        // §9.2 fingerprints what is on disk. A tab restored from a draft opens
        // dirty, and stamping that buffer into the record measured 0.667
        // containment against the file once the draft was discarded — below the
        // 0.80 threshold, so the record was orphaned and the file lost its
        // per-file settings.
        let onDisk = tab.document.isDirty
            ? (try? TextFile.read(contentsOf: url))?.text
            : tab.document.text
        guard let text = onDisk else {
            // §9.3 detached: nothing to fingerprint against, but an exact path
            // match needs none, and it still carries the overrides.
            if let record = records.record(forPath: url) {
                tab.recordID = record.id
                tab.settingOverrides = record.overrides
            }
            return
        }
        guard let record = records.adopt(url: url, text: text) else { return }
        tab.recordID = record.id
        // The record is the authority on reopening; in-memory overrides only
        // exist for a tab whose document has no record yet (§9.6).
        tab.settingOverrides = record.overrides
    }

    public func didSave(_ tab: TabModel) {
        guard let url = tab.document.url else { return }
        tab.isDetached = false
        tab.externalChange = nil
        // §9.6: the first save is where an untitled document's record is
        // created, adopting the overrides the tab held in memory; a Save As
        // takes the tab's record with it. Both are one upsert by path, so the
        // destination cannot end up with two records (§9.2).
        let claimed = records.claim(
            url: url, text: tab.document.text,
            overrides: tab.settingOverrides, preferring: tab.recordID
        ).id
        tab.recordID = claimed
        // §6.5's ignores raised before the record existed. `TabModel` has held
        // them since M8 and nothing folded them in, so every ignore made in an
        // untitled document was lost at the first save — the one moment the
        // record it belongs in comes into being.
        if !tab.pendingIgnores.isEmpty, var record = records.record(id: claimed) {
            record.ignoredSubstitutions.append(contentsOf: tab.pendingIgnores)
            records.upsert(record)
            tab.pendingIgnores = []
        }
        // The draft exists to survive a crash with unsaved work; a clean save
        // has none, and leaving it would offer to restore a stale copy of a
        // file that is already correct on disk.
        drafts.discard(tabID: tab.id)
        // Save As re-points the document root, so §9.4's fallback directory
        // moves with it; without this a note saved outside the vault kept
        // resolving `[[links]]` against wherever it used to live.
        attachResolver(to: tab)
        noteOwnWrite(tab, at: url)
        scheduleSessionSave()
    }

    public func didClose(_ tab: TabModel) {
        breadcrumb.end(RenderBreadcrumb.key(for: tab))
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

    /// §9.2's resolution step 3: "and a new record is created on first
    /// override". The guard is on the document's *url*, not on `recordID` —
    /// §9.6 holds an untitled document's overrides in memory until first save,
    /// and generalising that rule to every document is what silently dropped a
    /// reader's per-document font size on any file they did not also press ⌘S
    /// on.
    public func overridesChanged(_ tab: TabModel) {
        guard let url = tab.document.url else { return }     // §9.6: memory only
        // No override, no record: §9.2 leaves an opened file on the global
        // defaults, and reverting the last override should not leave one behind.
        guard tab.recordID != nil || !tab.settingOverrides.isEmpty else { return }
        tab.recordID = records.claim(
            url: url, text: Persistence.onDiskText(for: tab, at: url),
            overrides: tab.settingOverrides, preferring: tab.recordID,
            // The buffer may hold unsaved work; §9.2 refreshes a fingerprint on
            // open and on save, and this is neither.
            refreshingFingerprint: false
        ).id
    }

    /// §9.2 fingerprints what is on **disk**.
    ///
    /// `refreshingFingerprint: false` protects a record that already exists; a
    /// record being *created* takes its fingerprint from whatever text it is
    /// handed, and from here that is the live buffer. Tweaking the rendering
    /// while drafting is exactly what per-document settings are for, so the
    /// first override is often made over unsaved text — and a fingerprint of
    /// text that was never on disk disarms the rename-survival §9.2 exists for:
    /// discard the edits, rename the file, and the settings are gone.
    /// `attachRecord` reads the file for precisely this reason.
    static func onDiskText(for tab: TabModel, at url: URL) -> String {
        guard tab.document.isDirty else { return tab.document.text }
        return (try? TextFile.read(contentsOf: url))?.text ?? tab.document.text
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

    /// §9.3: "the app's own writes are suppressed by recording the inode and
    /// mtime it just wrote". The watcher that records the stamp has to be the
    /// one that sees the event — `rearmWatch` replaced it, so `suppress()`
    /// never consumed a stamp and instrumentation counted zero consumes on a
    /// real ⌘S. Self-echo was avoided only by the old watcher being
    /// deallocated before its settle fired, at the cost of two `O_EVTONLY`
    /// opens per save. `noteOwnWrite` re-arms onto the new inode itself.
    private func noteOwnWrite(_ tab: TabModel, at url: URL) {
        if let watcher = watchers[tab.id], watcher.url.canonicalKey == url.canonicalKey {
            watcher.noteOwnWrite()
        } else {
            rearmWatch(tab)     // Save As: a different file to watch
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
            // A failed read is not a missing file. `chmod 000` produced the
            // struck-through tab and "The file for this document is no longer
            // there" for a file that was right where the reader left it — and
            // an atomic write over a mode-000 file succeeds, so the Save As the
            // banner steers them into was not even necessary. The other member
            // of this bucket is an external write of undecodable bytes.
            if FileManager.default.fileExists(atPath: url.path) {
                tab.isUnreadable = true
            } else {
                tab.isDetached = true
            }
            return
        }
        tab.isUnreadable = false
        // A watch event is not evidence that the file changed: `.attrib` fires
        // for a `touch` or a `chmod`, and one `replaceItemAt` can deliver
        // several events. Reloading anyway is not free now that the buffer and
        // the undo stack travel together (§2.4) — the second reload of one
        // external save registered its step against the text the first had
        // already installed, so ⌘Z restored what was on screen and the reader's
        // way back was gone. Measured as a flaky test before it was understood.
        guard !tab.document.matches(file) else {
            tab.externalChange = nil        // there is nothing to choose between
            return
        }
        let line = tab.syncLine
        tab.document.adopt(file)
        tab.externalChange = nil
        tab.syncLine = line
        dismissTypographySession(for: tab)
        // §9.2 refreshes the fingerprint after an external reload too, so the
        // copy test's third case stays rare rather than becoming the norm for
        // every file edited elsewhere.
        if let id = tab.recordID {
            records.refresh(id, url: url, text: tab.document.text)
        }
        tab.scheduleRender(debounce: .zero)
    }

    /// §6.4's confirm walk holds absolute ranges into the buffer it was opened
    /// against (`TypographySession.documentRevision`), and the sheet's own
    /// before/after previews are read out of the live document — so once the
    /// buffer has been replaced underneath it, everything the sheet is showing
    /// is fiction. Taken down here rather than left to fail at Done, which is
    /// several decisions later.
    private func dismissTypographySession(for tab: TabModel) {
        guard let workspace, let session = workspace.typographySession,
              session.tab === tab, session.isStale
        else { return }
        workspace.typographySession = nil
        workspace.notify(
            "Review cancelled",
            """
            “\(tab.fileName)” changed on disk while you were reviewing it, so \
            nothing was applied. Run Fix Typography again to review the \
            document as it now stands.
            """)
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

    /// Everything that must reach disk before the process ends. Reached only
    /// from `applicationWillTerminate` / `applicationShouldTerminate`, so this
    /// is the *clean* quit: what carries §9.3's "a force-quit loses nothing" is
    /// the draft debounce, which has already written on its own.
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
        // Every dirty tab was just written with its current text, so the
        // queued writes hold nothing but older snapshots of the same buffers.
        drafts.cancelPending()
    }

    // MARK: - Restore

    /// §9.6: drafts are merged into restored tabs **by path before any tab is
    /// created**, so a draft and a session entry for one file never produce two
    /// tabs — which would each journal drafts and each write on ⌘S.
    public func restore(into workspace: Workspace) {
        // Read before a single tab exists, and cleared straight away: a second
        // crash must be judged on its own renders, not on the last run's.
        let suspects = breadcrumb.suspects()
        breadcrumb.forget()
        let state = session.load()
        var pending = drafts.all()
        var restoredAny = false
        // A restored tab does not always keep the id the session gave it: it
        // prefers the id of the draft it adopted, and a duplicated id is
        // refused outright (§9.6, and `session.json` is not trusted input).
        var tabForEntry: [UUID: TabModel.ID] = [:]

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
            guard let tab = workspace.restoreTab(entry: entry, draft: index.map { pending[$0] })
            else { continue }
            suspend(tab, if: suspects)
            // Consumed only now: a draft dropped from `pending` before a tab
            // exists for it is a draft nothing will ever offer again.
            if let index { rekey(pending.remove(at: index), to: tab) }
            tabForEntry[entry.id] = tab.id
            restoredAny = true
        }

        // A draft with no session entry still holds unsaved work: the crash may
        // have come before the session was written.
        for draft in pending {
            guard let tab = workspace.restoreTab(entry: nil, draft: draft) else { continue }
            suspend(tab, if: suspects)
            rekey(draft, to: tab)
            restoredAny = true
        }

        if restoredAny, let active = state.activeTabID {
            let id = tabForEntry[active] ?? active
            if workspace.tabs.contains(where: { $0.id == id }) { workspace.activeTabID = id }
        }
        // The debounced save captures the session when it is *scheduled*, and
        // every insert above scheduled one — the last of them before the active
        // tab was chosen. Re-schedule now that the workspace is whole.
        scheduleSessionSave()
    }

    /// §9.3: this document was being rendered when the app last died. It comes
    /// back with its text — which is what the reader came for, and what the
    /// crash loop was keeping from them — and without the render that killed it.
    private func suspend(_ tab: TabModel, if suspects: Set<String>) {
        guard suspects.contains(RenderBreadcrumb.key(for: tab)) else { return }
        tab.renderSuspended = true
    }

    /// `drafts/` is named by tab id, and restore does not always hand a tab the
    /// id its draft was written under: a session id duplicated across two
    /// entries forces a fresh one. The file left behind would then be deleted
    /// by whichever tab *did* take that id — verified, closing a clean tab
    /// destroyed a different tab's unsaved work.
    private func rekey(_ draft: Draft, to tab: TabModel) {
        guard draft.tabID != tab.id else { return }
        var moved = draft
        moved.tabID = tab.id
        drafts.writeNow(moved)
        drafts.discard(tabID: draft.tabID)
    }
}
