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
            case .message:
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
    let tab: TabModel
    @Environment(SettingsStore.self) private var settings

    private var swapPanes: Bool { settings.string("app.panes") == "renderedRight" }
    private var viewMode: String { settings.string("app.viewMode") }

    var body: some View {
        // `document.revision` is the dependency that makes typing visible:
        // NSTextStorage is not observable, so reading `text` alone never
        // re-runs this body (§2.4). The URL is the same trick for Save As,
        // which re-points the preview's document root (§4.1).
        let revision = tab.document.revision
        let url = tab.document.url

        Group {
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
