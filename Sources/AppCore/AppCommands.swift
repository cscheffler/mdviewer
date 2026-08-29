import SwiftUI

/// Menu bar (§9.3). Attach with `.commands { AppCommands(workspace:) }`.
public struct AppCommands: Commands {
    private let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New") { workspace.newDocument() }
                .keyboardShortcut("n", modifiers: .command)
            Button("Open…") { DocumentActions.showOpenPanel(workspace) }
                .keyboardShortcut("o", modifiers: .command)
        }

        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") {
                if let tab = workspace.activeTab { DocumentActions.close(tab, in: workspace) }
            }
            .keyboardShortcut("w", modifiers: .command)
            .disabled(workspace.activeTab == nil)

            Divider()

            Button("Save") {
                if let tab = workspace.activeTab { DocumentActions.save(tab, in: workspace) }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(workspace.activeTab == nil)

            Button("Save As…") {
                if let tab = workspace.activeTab { DocumentActions.saveAs(tab, in: workspace) }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(workspace.activeTab == nil)
        }

        CommandMenu("Navigate") {
            Button("Next Tab") { workspace.cycleTab(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { workspace.cycleTab(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            ForEach(1...9, id: \.self) { n in
                Button("Tab \(n)") { workspace.selectTab(at: n - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
        }
    }
}
