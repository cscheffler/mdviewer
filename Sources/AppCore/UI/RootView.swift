import SwiftUI

/// The single window (§9.3): one tab strip above one split pane.
public struct RootView: View {
    @Environment(Workspace.self) private var workspace

    public init() {}

    public var body: some View {
        @Bindable var workspace = workspace

        VStack(spacing: 0) {
            TabBar()
            if let tab = workspace.activeTab {
                DocumentPane(tab: tab)
                    .id(tab.id)
            } else {
                EmptyStateView()
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        .alert(
            "Couldn’t complete that",
            isPresented: Binding(
                get: { workspace.lastError != nil },
                set: { if !$0 { workspace.clearError() } }
            )
        ) {
            Button("OK") { workspace.clearError() }
        } message: {
            Text(workspace.lastError ?? "")
        }
    }
}

/// Rendered left, source right — as specified in the brief. `swapPanes`
/// inverts it for the conventional arrangement.
struct DocumentPane: View {
    let tab: TabModel
    @AppStorage("swapPanes") private var swapPanes = false

    var body: some View {
        HSplitView {
            if swapPanes {
                source
                preview
            } else {
                preview
                source
            }
        }
    }

    private var preview: some View {
        PreviewPane(text: tab.document.text)
            .frame(minWidth: 240)
    }

    private var source: some View {
        SourceEditor(document: tab.document)
            .frame(minWidth: 240)
    }
}
