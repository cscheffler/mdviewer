import SwiftUI

/// The single window (§9.3): one tab strip above one split pane.
public struct RootView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(SettingsStore.self) private var settings

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            TabBar()
            if let tab = workspace.activeTab {
                // Deliberately not keyed by `tab.id`: that rebuilds the
                // NSTextView and the WKWebView on every tab switch, losing the
                // caret and both scroll positions — and M1's morph and M4's
                // sync both need a web view that outlives the switch (§4.2).
                DocumentPane(tab: tab)
            } else {
                EmptyStateView()
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        // §6.5's live count, which doubles as the fix-all control. There was no
        // toolbar at all, so neither existed.
        .toolbar { ToolbarItem(placement: .primaryAction) { TypographyToolbarItem() } }
        // §4.3 and §8.5: the settings a tab caches are pushed from here, where
        // every open tab is in view, rather than from `DocumentPane`, which is
        // built only for the frontmost one. `onChange` fires on a *change*, so
        // a handler inside the pane could not fire on a tab switch — the
        // globals it observes have not moved — and a background tab kept the
        // built-in defaults: line numbers rendered in tab 1 and not in tab 2
        // from the same global, and a newly opened tab debounced at 120 ms
        // whatever §8.5 said. Keying the value by tab makes opening one a
        // change like any other.
        .onChange(of: settings.tabSettings(for: workspace.tabs), initial: true) { _, _ in
            settings.pushSettings(to: workspace.tabs)
        }
        // §9.4: a new root means a new index, and every open document's
        // wiki-links resolve against it.
        .onChange(of: settings.string("app.vaultRoot")) { _, _ in
            workspace.persistence?.applyVaultRoot()
        }
        // §6.4's confirm walk. A sheet rather than a window: it is a decision
        // about the document in front of the reader.
        .sheet(item: Binding(
            get: { workspace.typographySession },
            set: { workspace.typographySession = $0 }
        )) { session in
            TypographySheet(session: session)
        }
        .onDrop(of: FileDrop.types, isTargeted: nil) { providers in
            FileDrop.accept(providers, in: workspace)
        }
        .alert(
            workspace.alert?.title ?? "",
            isPresented: Binding(
                get: { workspace.alert != nil },
                set: { if !$0 { workspace.clearAlert() } }
            ),
            presenting: workspace.alert
        ) { alert in
            switch alert {
            case .message, .notice:
                Button("OK") { workspace.clearAlert() }
            case .pathAlreadyOpen(let clash, _):
                Button("Switch to Tab") {
                    workspace.clearAlert()
                    workspace.activeTabID = clash.id
                }
                Button("Cancel", role: .cancel) { workspace.clearAlert() }
            case .encodingCannotRepresent(let tab, let destination, _):
                Button("Save as UTF-8") {
                    workspace.clearAlert()
                    DocumentActions.saveAsUTF8(tab, to: destination, in: workspace)
                }
                Button("Cancel", role: .cancel) { workspace.clearAlert() }
            }
        } message: { alert in
            Text(alert.detail)
        }
    }
}

/// Rendered left, source right — as specified in the brief. §8.5's pane
/// arrangement inverts it for the conventional layout.
struct DocumentPane: View {
    @Environment(Workspace.self) private var workspace
    @Environment(SettingsStore.self) private var settings
    let tab: TabModel

    private var swapPanes: Bool { settings.string("app.panes") == "renderedRight" }
    private var viewMode: String { settings.string("app.viewMode") }

    var body: some View {
        // `document.revision` is the dependency that makes typing visible:
        // NSTextStorage is not observable, so reading `text` alone never
        // re-runs this body (§2.4). The URL is the same trick for Save As,
        // which re-points the preview's document root (§4.1).
        let revision = tab.document.revision
        let url = tab.document.url

        VStack(spacing: 0) {
            DocumentBanner(tab: tab)
            panes(revision: revision, url: url)
        }
        // §9.3: dirty buffers are journalled once typing stops. `revision` is
        // the observable edit signal — nothing else here sees a keystroke.
        .onChange(of: revision, initial: true) { _, _ in
            workspace.persistence?.documentChanged(tab)
            // §6.5's toolbar count. Off-main and debounced, so this is the same
            // shape as the render above it rather than work on the keystroke.
            tab.recountSuggestions(rules: settings.typographyRules,
                                   ignores: TypographyActions.ignores(for: tab, in: settings))
        }
        // §6.5's count is per document, and this pane is deliberately *not*
        // keyed by `tab.id` (see `RootView`) — so the value `.onChange(of:
        // revision)` remembers is shared across tabs, and every freshly loaded
        // document has `revision == 0`. A tab that was not active when the pane
        // appeared therefore never recounted: verified in the running app, a
        // restored session's second tab read "0 typography suggestions" with
        // the toolbar control disabled while the live red marks were plainly
        // visible in the source pane, and Fix Typography then reported "8
        // changes". §6.5 promises "a live count, which doubles as the fix-all
        // control".
        .onChange(of: tab.id, initial: true) { _, _ in
            tab.recountSuggestions(rules: settings.typographyRules,
                                   ignores: TypographyActions.ignores(for: tab, in: settings))
        }
        // A rule the reader turned off changes what would be marked, and so
        // what the toolbar is offering to fix.
        .onChange(of: settings.typographyRules) { _, _ in
            tab.recountSuggestions(rules: settings.typographyRules,
                                   ignores: TypographyActions.ignores(for: tab, in: settings))
        }
        // §4.3: the structural settings are the only ones that re-render, and
        // they are pushed from `RootView`, where every tab is in view.
        .onChange(of: tab.syncLine) { _, _ in
            workspace.persistence?.scheduleSessionSave()
        }
    }

    @ViewBuilder
    private func panes(revision: Int, url: URL?) -> some View {
        switch viewMode {
        case "sourceOnly":
            source
        case "renderedOnly":
            preview(revision: revision, url: url)
        default:
            HSplitView {
                if swapPanes {
                    source
                    preview(revision: revision, url: url)
                } else {
                    preview(revision: revision, url: url)
                    source
                }
            }
        }
    }

    private func preview(revision: Int, url: URL?) -> some View {
        PreviewPane(tab: tab, revision: revision, documentURL: url,
                    style: settings.previewStyle(for: tab))
            .frame(minWidth: 240)
    }

    private var source: some View {
        SourceEditor(tab: tab)
            .frame(minWidth: 240)
    }
}
