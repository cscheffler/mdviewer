import AppKit
import UniformTypeIdentifiers

/// Panel-driven document operations, shared by the menu commands, the tab
/// strip and the empty state.
///
/// Panels and prompts are sheets on the one window, so they are asynchronous;
/// the public entry points are the fire-and-forget forms the UI calls, and the
/// `…ing` forms are what a caller awaits when the answer matters (⌘Q).
@MainActor
public enum DocumentActions {
    /// `net.daringfireball.markdown` is the real type; `public.markdown` does
    /// not exist (§9.5).
    static var markdownTypes: [UTType] {
        [UTType("net.daringfireball.markdown"), .plainText].compactMap { $0 }
    }

    // MARK: - Opening and creating

    /// Every one of these raises the window first: with it closed, ⌘N and ⌘O
    /// would otherwise mutate the workspace where nobody can see it (§9.6).
    public static func newDocument(in workspace: Workspace) {
        MainWindow.present()
        workspace.newDocument()
    }

    public static func open(_ urls: [URL], at index: Int? = nil, in workspace: Workspace) {
        MainWindow.present()
        workspace.open(urls, at: index)
    }

    public static func showOpenPanel(_ workspace: Workspace) {
        MainWindow.present()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = markdownTypes
        Task {
            guard await present(panel) == .OK else { return }
            workspace.open(panel.urls)
        }
    }

    // MARK: - Saving

    /// ⌘S. An untitled document has nowhere to write, so it becomes Save As.
    /// §9.3: a detached document has no backing file, so ⌘S opens Save As
    /// rather than silently recreating the file at a path the reader may have
    /// deliberately moved away from. §9.6 says the same of an untitled one.
    public static func save(_ tab: TabModel, in workspace: Workspace) {
        guard !tab.isDetached else { return saveAs(tab, in: workspace) }
        Task { _ = await saving(tab, in: workspace) }
    }

    public static func saveAs(_ tab: TabModel, in workspace: Workspace) {
        Task { _ = await savingAs(tab, in: workspace) }
    }

    /// The way out of a refused encode (§3.1): retry the same destination as
    /// UTF-8 rather than write `?` over the characters that did not fit.
    public static func saveAsUTF8(_ tab: TabModel, to destination: URL?, in workspace: Workspace) {
        tab.document.convertToUTF8()
        workspace.save(tab, to: destination)
    }

    static func saving(_ tab: TabModel, in workspace: Workspace) async -> Bool {
        tab.document.isUntitled
            ? await savingAs(tab, in: workspace)
            : workspace.save(tab)
    }

    static func savingAs(_ tab: TabModel, in workspace: Workspace) async -> Bool {
        MainWindow.present()
        let panel = NSSavePanel()
        panel.allowedContentTypes = markdownTypes
        panel.nameFieldStringValue = tab.document.url?.lastPathComponent
            ?? "\(tab.document.untitledName).md"
        // §9.3: the sheet is "defaulted to the old location". A detached
        // document still holds the url its file used to be at, so the reader
        // lands where the file was rather than wherever the panel was last.
        panel.directoryURL = tab.document.url?.deletingLastPathComponent()
        panel.canCreateDirectories = true
        guard await present(panel) == .OK, let url = panel.url else { return false }
        return workspace.save(tab, to: url)
    }

    // MARK: - Closing

    /// The only route to closing a tab. Closing a dirty one prompts; an
    /// untouched untitled buffer does not (§9.6).
    public static func close(_ tab: TabModel, in workspace: Workspace) {
        Task { _ = await closing(tab, in: workspace) }
    }

    /// Returns false when the user cancelled, so ⌘Q can stop.
    static func closing(_ tab: TabModel, in workspace: Workspace) async -> Bool {
        guard workspace.needsSavePrompt(tab) else {
            workspace.removeDiscardingChanges(tab)
            return true
        }
        // Show what is being asked about before asking.
        workspace.activeTabID = tab.id
        MainWindow.present()

        let alert = NSAlert()
        alert.messageText = "Save changes to “\(tab.title)” before closing?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")

        switch await present(alert) {
        case .alertFirstButtonReturn:
            guard await saving(tab, in: workspace) else { return false }
            workspace.removeDiscardingChanges(tab)
            return true
        case .alertSecondButtonReturn:
            workspace.removeDiscardingChanges(tab)
            return true
        default:
            return false
        }
    }

    /// ⌘Q with unsaved work. M0 has no draft journal — that is M6 — so every
    /// dirty tab is reviewed in turn and a cancel anywhere cancels the quit.
    public static func reviewBeforeQuitting(_ workspace: Workspace) async -> Bool {
        for tab in workspace.tabs where workspace.needsSavePrompt(tab) {
            guard await closing(tab, in: workspace) else { return false }
        }
        return true
    }

    // MARK: - Sheets

    private static func present(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
        guard let host = MainWindow.sheetHost else { return panel.runModal() }
        return await panel.beginSheetModal(for: host)
    }

    private static func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let host = MainWindow.sheetHost else { return alert.runModal() }
        return await alert.beginSheetModal(for: host)
    }
}
