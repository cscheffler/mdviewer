import SwiftUI

/// Shown when the last tab closes. The window stays open rather than closing,
/// because one window holds all session state (§9.6).
struct EmptyStateView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 52, weight: .thin))
                .foregroundStyle(.tertiary)
            Text("No Document Open")
                .font(.title2.weight(.medium))
            VStack(spacing: 8) {
                shortcut("New Document", "⌘N") { workspace.newDocument() }
                shortcut("Open…", "⌘O") { openPanel() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    private func shortcut(_ title: String, _ key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(key).foregroundStyle(.secondary).monospaced()
            }
            .frame(width: 210)
        }
        .buttonStyle(.bordered)
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            workspace.open(panel.urls)
        }
    }
}
