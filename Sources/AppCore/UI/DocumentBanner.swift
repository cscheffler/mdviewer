import SwiftUI

/// §9.3's non-blocking notice over a document whose file moved underneath it.
///
/// Non-blocking is the point: a modal would interrupt typing to ask about a
/// change the reader may not care about yet. The buffer stays editable while
/// the banner waits.
struct DocumentBanner: View {
    @Environment(Workspace.self) private var workspace
    let tab: TabModel

    var body: some View {
        if tab.isDetached {
            banner(
                icon: "questionmark.folder",
                tint: .orange,
                message: "The file for this document is no longer there. Your text is safe — save it somewhere to keep it."
            ) {
                Button("Save As…") { DocumentActions.saveAs(tab, in: workspace) }
            }
        } else if tab.externalChange != nil {
            banner(
                icon: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
                tint: .accentColor,
                message: "This file changed on disk while you were editing it."
            ) {
                Button("Reload and Discard Mine") { workspace.persistence?.reload(tab) }
                Button("Keep Mine") { workspace.persistence?.keepMine(tab) }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func banner(
        icon: String, tint: Color, message: String,
        @ViewBuilder actions: () -> some View
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            actions()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }
}
