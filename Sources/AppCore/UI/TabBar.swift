import SwiftUI

/// The in-app tab strip (§9.3). Chosen over NSDocument's window tabs for
/// control over the strip, at the cost of the machinery in §9.
struct TabBar: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { strip in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { index, tab in
                        TabChip(tab: tab, index: index, isActive: tab.id == workspace.activeTabID)
                            .id(tab.id)
                            .onTapGesture { workspace.activeTabID = tab.id }
                    }
                    Button {
                        DocumentActions.newDocument(in: workspace)
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 28, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help("New Document (⌘N)")
                    Spacer(minLength: 0)
                }
            }
            // Every route to a selection ends here — ⌘⇧[ / ⌘⇧], ⌘1–9, a file
            // arriving from Finder, the strip itself — so scrolling the choice
            // into view belongs to the selection, not to any one of them. With
            // 14 tabs open, ⌘⇧] eight times switched document after document
            // with no visible selected tab at all (§9.3).
            .onChange(of: workspace.activeTabID, initial: true) { _, id in
                guard let id else { return }
                // §11: no smooth scrolling under Reduce Motion.
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    strip.scrollTo(id, anchor: .center)
                }
            }
        }
        .frame(height: 30)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        // Files dropped past the last tab land at the end (§9.5).
        .onDrop(of: FileDrop.types, isTargeted: nil) { providers in
            FileDrop.accept(providers, at: workspace.tabs.count, in: workspace)
        }
    }
}

private struct TabChip: View {
    @Environment(Workspace.self) private var workspace
    let tab: TabModel
    let index: Int
    let isActive: Bool
    @State private var isHovering = false
    @State private var isDropTarget = false

    var body: some View {
        HStack(spacing: 6) {
            Button {
                // Through DocumentActions, never Workspace directly: this
                // button once closed dirty documents without a prompt.
                DocumentActions.close(tab, in: workspace)
            } label: {
                Image(systemName: isHovering ? "xmark.circle.fill" : "circle.fill")
                    .font(.system(size: tab.isDirty && !isHovering ? 7 : 11))
                    .opacity(isHovering ? 0.8 : (tab.isDirty ? 0.7 : 0))
            }
            .buttonStyle(.plain)
            .frame(width: 12)
            .help("Close Tab (⌘W)")

            // §9.3: a detached tab's title is struck through — the buffer is
            // intact, but nothing on disk is behind it any more.
            Text(tab.title)
                .strikethrough(tab.isDetached)
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(isActive ? .primary : .secondary)
                // The label may be front matter's title rather than the file's
                // name (§3.4), so the name has to be somewhere.
                .help(tab.fileName)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .frame(minWidth: 96, maxWidth: 200)
        .background(isActive ? AnyShapeStyle(.selection.opacity(0.35)) : AnyShapeStyle(.clear))
        .overlay(alignment: .trailing) { Divider() }
        .overlay(alignment: .leading) {
            Rectangle()
                .frame(width: 2)
                .foregroundStyle(.tint)
                .opacity(isDropTarget ? 1 : 0)
        }
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .onDrag { NSItemProvider(object: tab.id.uuidString as NSString) }
        .onDrop(of: TabDrop.types, isTargeted: $isDropTarget) { providers in
            TabDrop.accept(providers, at: index, in: workspace)
        }
    }
}
