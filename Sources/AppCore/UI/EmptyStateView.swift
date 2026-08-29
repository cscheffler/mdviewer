import SwiftUI

/// Shown when the last tab closes. The window stays open rather than closing,
/// because one window holds all session state (§9.6).
struct EmptyStateView: View {
    @Environment(Workspace.self) private var workspace

    private var recents: [URL] { Array(workspace.recentDocuments.prefix(6)) }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 52, weight: .thin))
                .foregroundStyle(.tertiary)
            Text("No Document Open")
                .font(.title2.weight(.medium))
            VStack(spacing: 8) {
                shortcut("New Document", "⌘N") {
                    DocumentActions.newDocument(in: workspace)
                }
                shortcut("Open…", "⌘O") {
                    DocumentActions.showOpenPanel(workspace)
                }
            }
            if !recents.isEmpty { recentsList }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    /// §9.6 asks for a Recents list here; §9.5's `noteNewRecentDocumentURL`
    /// keeps it filled without adopting NSDocument.
    private var recentsList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Recent")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            ForEach(recents, id: \.self) { url in
                Button {
                    DocumentActions.open([url], in: workspace)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                        Text(url.lastPathComponent).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(width: 210, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.link)
                .help(url.path(percentEncoded: false))
            }
        }
        .padding(.top, 6)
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
}
