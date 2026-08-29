import AppKit
import UniformTypeIdentifiers

/// Panel-driven document operations, shared by the menu commands and the
/// empty state.
@MainActor
public enum DocumentActions {
    /// `net.daringfireball.markdown` is the real type; `public.markdown` does
    /// not exist (§9.5).
    static var markdownTypes: [UTType] {
        [UTType("net.daringfireball.markdown"), .plainText].compactMap { $0 }
    }

    public static func showOpenPanel(_ workspace: Workspace) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = markdownTypes
        guard panel.runModal() == .OK else { return }
        workspace.open(panel.urls)
    }

    /// ⌘S. An untitled document has nowhere to write, so it becomes Save As.
    public static func save(_ tab: TabModel, in workspace: Workspace) {
        if tab.document.isUntitled {
            saveAs(tab, in: workspace)
        } else {
            _ = workspace.save(tab)
        }
    }

    public static func saveAs(_ tab: TabModel, in workspace: Workspace) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = markdownTypes
        panel.nameFieldStringValue = tab.document.url?.lastPathComponent
            ?? "\(tab.document.untitledName).md"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = workspace.save(tab, to: url)
    }

    /// Closing a dirty tab prompts; an untouched untitled buffer does not.
    public static func close(_ tab: TabModel, in workspace: Workspace) {
        guard workspace.needsSavePrompt(tab) else {
            workspace.close(tab)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Save changes to “\(tab.title)” before closing?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            save(tab, in: workspace)
            if !tab.document.isDirty { workspace.close(tab) }
        case .alertSecondButtonReturn:
            workspace.close(tab)
        default:
            break
        }
    }
}
