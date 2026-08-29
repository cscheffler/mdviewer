import SwiftUI

/// The in-app tab strip (§9.3). Chosen over NSDocument's window tabs for
/// control over the strip, at the cost of the machinery in §9.
struct TabBar: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(workspace.tabs) { tab in
                    TabChip(tab: tab, isActive: tab.id == workspace.activeTabID)
                        .onTapGesture { workspace.activeTabID = tab.id }
                }
                Button {
                    workspace.newDocument()
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 28, height: 26)
                }
                .buttonStyle(.plain)
                .help("New Document (⌘N)")
                Spacer(minLength: 0)
            }
        }
        .frame(height: 30)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct TabChip: View {
    @Environment(Workspace.self) private var workspace
    let tab: TabModel
    let isActive: Bool
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 6) {
            Button {
                workspace.close(tab)
            } label: {
                Image(systemName: isHovering || tab.isDirty
                      ? (isHovering ? "xmark.circle.fill" : "circle.fill")
                      : "circle.fill")
                    .font(.system(size: tab.isDirty && !isHovering ? 7 : 11))
                    .opacity(isHovering ? 0.8 : (tab.isDirty ? 0.7 : 0))
            }
            .buttonStyle(.plain)
            .frame(width: 12)
            .help("Close Tab (⌘W)")

            Text(tab.title)
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(isActive ? .primary : .secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .frame(minWidth: 96, maxWidth: 200)
        .background(isActive ? AnyShapeStyle(.selection.opacity(0.35)) : AnyShapeStyle(.clear))
        .overlay(alignment: .trailing) { Divider() }
        .contentShape(.rect)
        .onHover { isHovering = $0 }
    }
}
