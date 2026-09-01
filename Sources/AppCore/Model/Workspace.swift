import AppKit
import Foundation
import Observation

/// Something the window has to tell the user about. Typed rather than a bare
/// string so a Save As clash can name the tab holding the path and offer to
/// switch to it (§9.6), and a refused encode can offer UTF-8 (§3.1), instead
/// of a dead-end OK.
public enum WorkspaceAlert {
    case message(String)
    /// An outcome worth stating that is not a failure — §6.4's summary is the
    /// first. Reusing `.message` titled a successful run "Couldn't complete
    /// that", which is exactly backwards.
    case notice(title: String, detail: String)
    case pathAlreadyOpen(TabModel, URL)
    case encodingCannotRepresent(TabModel, URL?, String.Encoding)
}

@MainActor
extension WorkspaceAlert {
    var title: String {
        switch self {
        case .message:
            "Couldn’t complete that"
        case .notice(let title, _):
            title
        case .pathAlreadyOpen(_, let url):
            "“\(url.lastPathComponent)” is already open"
        case .encodingCannotRepresent(_, _, let encoding):
            "This document can’t be saved as \(TextFileError.name(of: encoding))"
        }
    }

    var detail: String {
        switch self {
        case .message(let text):
            text
        case .notice(_, let detail):
            detail
        case .pathAlreadyOpen(let clash, _):
            """
            It’s open in the tab “\(clash.title)”. Two tabs over one file would \
            save over each other, so the destination was refused.
            """
        case .encodingCannotRepresent(_, _, let encoding):
            """
            It contains characters \(TextFileError.name(of: encoding)) has no \
            room for. Saving as UTF-8 keeps them; the file was left as it was.
            """
        }
    }
}

/// The single window's state (§2.4). Owns the tab array and every route by
/// which a document enters the app (§9.5).
@MainActor
@Observable
public final class Workspace {
    public private(set) var tabs: [TabModel] = []
    public private(set) var alert: WorkspaceAlert?

    /// Which tab is in front. §9.3 persists the selection, and the strip, the
    /// menu, ⌘1–9 and restore all assign this directly — so the session save
    /// hangs off the property rather than off each caller, which is how
    /// `selectTab` and `cycleTab` came to persist nothing at all.
    public var activeTabID: TabModel.ID? {
        get { selection }
        set {
            guard newValue != selection else { return }
            selection = newValue
            persistence?.scheduleSessionSave()
        }
    }

    private var selection: TabModel.ID?

    /// The standard Recents list, populated without adopting `NSDocument`
    /// (§9.5). Mirrored here so the menu and the empty state observe it.
    public private(set) var recentDocuments: [URL] = []

    /// §6.4's confirm walk, while one is open.
    public var typographySession: TypographySession?

    /// §9. Optional so a model-level test can run with no filesystem behind it.
    @ObservationIgnored public weak var persistence: Persistence?

    public init() {
        recentDocuments = NSDocumentController.shared.recentDocumentURLs
    }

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
    public func open(_ url: URL, at index: Int? = nil) -> TabModel? {
        do {
            return try opening(url, at: index)
        } catch {
            alert = .message(error.localizedDescription)
            return nil
        }
    }

    /// The open itself, with the failure left for the caller to present: one
    /// file's failure is an alert, several files' failures are one alert.
    private func opening(_ url: URL, at index: Int?) throws -> TabModel {
        if let existing = existingTab(for: url) {
            activeTabID = existing.id
            return existing
        }
        let tab = TabModel(document: try Document.open(url))
        insert(tab, at: index, activate: true)
        noteRecent(url)
        return tab
    }

    /// Finder can hand over several files at once. They open in the order
    /// given, with the first becoming active (§9.5).
    ///
    /// Failures are collected rather than assigned one at a time: `alert` is a
    /// single slot, and writing into it inside the loop meant the reader was
    /// told about the *last* failure only. Verified with three files, two of
    /// them unreadable: one alert, naming the second, and the first file's
    /// absence from the tab strip was the only sign it had not opened. A mixed
    /// Finder drag reaches this path with no type filtering at all
    /// (`Drops.swift`), so several failures at once is ordinary.
    public func open(_ urls: [URL], at index: Int? = nil) {
        var insertion = index
        var first: TabModel?
        var failures: [(name: String, reason: String)] = []
        for url in urls {
            let count = tabs.count
            do {
                let tab = try opening(url, at: insertion)
                if first == nil { first = tab }
                // Only a newly created tab advances the drop position; an
                // already-open file was merely focused.
                if tabs.count > count, insertion != nil { insertion! += 1 }
            } catch {
                failures.append((url.lastPathComponent, error.localizedDescription))
            }
        }
        if let first { activeTabID = first.id }
        report(failures)
    }

    private func report(_ failures: [(name: String, reason: String)]) {
        switch failures.count {
        case 0:
            break
        case 1:
            alert = .message(failures[0].reason)
        default:
            alert = .notice(
                title: "\(failures.count) files couldn’t be opened",
                detail: failures.map { "“\($0.name)” — \($0.reason)" }
                    .joined(separator: "\n"))
        }
    }

    private func noteRecent(_ url: URL) {
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        recentDocuments = NSDocumentController.shared.recentDocumentURLs
    }

    public func clearRecentDocuments() {
        NSDocumentController.shared.clearRecentDocuments(nil)
        recentDocuments = NSDocumentController.shared.recentDocumentURLs
    }

    // MARK: - Creating

    @discardableResult
    public func newDocument() -> TabModel {
        let document = Document()
        document.untitledName = nextUntitledName()
        let tab = TabModel(document: document)
        // §1's definition of done is "⌘N, type, ⌘S", and that sequence
        // produced nothing: pressing ⌘N with the preview in front left focus
        // in the preview, so every keystroke went to a web view showing
        // "Nothing to preview yet." (§11).
        tab.wantsEditorFocus = true
        insert(tab, at: nil, activate: true)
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

    /// §9.3's restore, which must not go through `open`: a draft's buffer is
    /// the authority over what is on disk, and re-reading the file would
    /// discard exactly the unsaved work the draft exists to preserve.
    func restoreTab(entry: SessionTab?, draft: Draft?) -> TabModel? {
        let url = entry?.url ?? draft?.url
        if let url, let existing = existingTab(for: url) { return existing }

        let document: Document
        var detached = false
        if let url {
            if let file = try? TextFile.read(contentsOf: url) {
                document = Document(file: file, url: url)
                if let draft, draft.text != file.text {
                    // Unsaved work outlives the file it came from: restored dirty,
                    // which is what makes the tab's dot and ⌘W's prompt correct.
                    document.replaceText(draft.text, markingDirty: true)
                }
            } else if let draft {
                // §9.3's detached state, and the one this draft was journalled
                // for: the file is gone, the typing is not. Making the tab
                // conditional on the file being readable cost the whole buffer
                // — no tab, no banner, no alert — while `DocumentBanner` had
                // been promising "Your text is safe" right up to the quit.
                document = Document(url: url)
                document.replaceText(draft.text, markingDirty: true)
                detached = true
            } else {
                // A file that has gone missing since the session was written,
                // with no unsaved work riding on it, is not an error worth an
                // alert at launch; it simply does not come back.
                return nil
            }
        } else {
            document = Document()
            document.untitledName = entry?.untitledName ?? draft?.untitledName
                ?? nextUntitledName()
            if let draft, !draft.text.isEmpty {
                document.replaceText(draft.text, markingDirty: true)
            }
        }

        // The draft's id in preference to the session's: `drafts/` is named by
        // it (§9.3), and a tab that took the session id instead would never
        // discard the draft it had just adopted. A duplicate is refused — two
        // live tabs on one id means one tab's close deletes the other's draft
        // and evicts its watch, and `session.json` is not trusted input.
        let preferred = draft?.tabID ?? entry?.id ?? UUID()
        let tab = TabModel(
            document: document,
            id: tabs.contains { $0.id == preferred } ? UUID() : preferred
        )
        tab.isDetached = detached
        tab.syncLine = entry?.syncLine ?? 1
        let location = min(max(entry?.selectedLocation ?? 0, 0), document.storage.length)
        tab.selectedRange = NSRange(location: location, length: 0)
        insert(tab, at: nil, activate: tabs.isEmpty)
        if let url, !detached { noteRecent(url) }
        return tab
    }

    private func insert(_ tab: TabModel, at index: Int?, activate: Bool) {
        tabs.insert(tab, at: min(max(index ?? tabs.count, 0), tabs.count))
        if activate { activeTabID = tab.id }
        // §9's per-tab wiring — record, overrides, watch, wiki resolver — hangs
        // off the one funnel every creation route already goes through. Wired
        // per call site instead, `newDocument` was missed, and a ⌘N note
        // rendered every `[[link]]` broken for the rest of the session.
        persistence?.didOpen(tab)
    }

    // MARK: - Closing

    /// Removes a tab without asking. Deliberately not `public`: every route a
    /// user can reach goes through `DocumentActions.close`, which prompts
    /// first. The strip's ✕ once called this directly and destroyed dirty
    /// buffers silently while ⌘W prompted.
    ///
    /// Closing the last tab empties the window rather than closing it — one
    /// window holds all session state (§9.6).
    func removeDiscardingChanges(_ tab: TabModel) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: index)
        persistence?.didClose(tab)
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

    @discardableResult
    public func save(_ tab: TabModel, to destination: URL? = nil) -> Bool {
        if let destination, let clash = tabBlockingSaveAs(of: tab, to: destination) {
            alert = .pathAlreadyOpen(clash, destination)
            return false
        }
        do {
            try tab.document.save(to: destination)
            if let url = tab.document.url { noteRecent(url) }
            persistence?.didSave(tab)
            return true
        } catch TextFileError.notEncodable(let encoding) {
            alert = .encodingCannotRepresent(tab, destination, encoding)
            return false
        } catch {
            alert = .message(error.localizedDescription)
            return false
        }
    }

    /// Surfaces a failure the reader needs to know about — §10's export
    /// writes a file, and a write that fails silently is a file they think
    /// they have.
    public func report(_ message: String) { alert = .message(message) }

    /// An outcome, not a failure (§6.4's summary).
    public func notify(_ title: String, _ detail: String) {
        alert = .notice(title: title, detail: detail)
    }

    public func clearAlert() { alert = nil }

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

    /// Drag-to-reorder (§9.3). `destination` is the slot the tab lands in,
    /// counted before the tab is lifted out.
    public func move(from source: Int, to destination: Int) {
        guard tabs.indices.contains(source),
              destination >= 0, destination <= tabs.count
        else { return }
        let tab = tabs.remove(at: source)
        tabs.insert(tab, at: destination > source ? destination - 1 : destination)
        // §9.3: "order and selection persist across launches". Nothing else on
        // this path touches `session.json` — a reorder survived only a clean
        // quit, where `flushOnQuit` happens to write the current order.
        persistence?.scheduleSessionSave()
    }

    /// The keyboard route to the same reordering.
    public func moveActiveTab(by offset: Int) {
        guard let source = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        let destination = source + offset
        guard tabs.indices.contains(destination) else { return }
        move(from: source, to: destination > source ? destination + 1 : destination)
    }
}
