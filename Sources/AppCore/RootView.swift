import SwiftUI

/// Root window content. Public because the executable target constructs it.
/// Child views below stay internal — only what crosses the module boundary
/// needs `public`.
public struct RootView: View {
    @Environment(AppModel.self) private var model

    public init() {}

    public var body: some View {
        @Bindable var model = model

        NavigationSplitView {
            List(model.items, selection: $model.selection) { item in
                Text(item.title).tag(item.id)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            if let item = model.selectedItem {
                DetailView(item: item)
            } else {
                ContentUnavailableView("No Selection", systemImage: "square.dashed")
            }
        }
        .toolbar {
            ToolbarItem {
                Button("Add", systemImage: "plus") { model.addItem() }
            }
        }
    }
}

struct DetailView: View {
    let item: Item

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.title).font(.largeTitle.bold())
            Text(item.detail.isEmpty ? "No detail." : item.detail)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(24)
        .background(VisualEffectBackground())
    }
}
