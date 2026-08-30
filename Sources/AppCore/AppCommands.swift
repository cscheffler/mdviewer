import SwiftUI

/// Menu bar (§9.3). Attach with `.commands { AppCommands(workspace:) }`.
public struct AppCommands: Commands {
    private let workspace: Workspace
    private let settings: SettingsStore

    /// §3.5's three modes, kept in the View menu as a shortcut to the setting
    /// the Settings window now owns (§8.3). It writes to whichever scope that
    /// window is showing, so the menu can never disagree with it.
    private var footnoteBinding: Binding<FootnotePlacement> {
        Binding(
            get: {
                FootnotePlacement(
                    rawValue: settings.string("footnotes.placement", for: workspace.activeTab)
                ) ?? .endOfDocument
            },
            set: {
                settings.set("footnotes.placement", .choice($0.rawValue),
                             scope: settings.scope, for: workspace.activeTab)
            }
        )
    }

    public init(workspace: Workspace, settings: SettingsStore) {
        self.workspace = workspace
        self.settings = settings
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New") { DocumentActions.newDocument(in: workspace) }
                .keyboardShortcut("n", modifiers: .command)
            Button("Open…") { DocumentActions.showOpenPanel(workspace) }
                .keyboardShortcut("o", modifiers: .command)
            // Recents comes from NSDocumentController without adopting
            // NSDocument (§9.5); this is the menu route to it.
            Menu("Open Recent") {
                ForEach(workspace.recentDocuments, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        DocumentActions.open([url], in: workspace)
                    }
                }
                Divider()
                Button("Clear Menu") { workspace.clearRecentDocuments() }
            }
            .disabled(workspace.recentDocuments.isEmpty)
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

        // A `Window` scene contributes nothing to the Window menu, so with the
        // window closed there would be no keyboard route back to it — only
        // the Dock icon (§9.6).
        CommandGroup(after: .windowList) {
            Button("MDViewer Window") { MainWindow.present() }
                .keyboardShortcut("0", modifiers: .command)
        }

        // §5's find bar has no other way to be opened: SwiftUI contributes no
        // Find menu, so ⌘F reached nothing at all.
        CommandGroup(after: .textEditing) {
            Menu("Find") {
                Button("Find…") { FindCommands.perform(.showFindInterface) }
                    .keyboardShortcut("f", modifiers: .command)
                Button("Find Next") { FindCommands.perform(.nextMatch) }
                    .keyboardShortcut("g", modifiers: .command)
                Button("Find Previous") { FindCommands.perform(.previousMatch) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Use Selection for Find") { FindCommands.perform(.setSearchString) }
                    .keyboardShortcut("e", modifiers: .command)
            }
        }

        // Into SwiftUI's own View menu, not a second one beside it:
        // `CommandMenu("View")` is a *new* top-level menu, and the bar read
        // File, Edit, View, View, Navigate.
        CommandGroup(after: .toolbar) {
            Picker("Footnotes", selection: footnoteBinding) {
                ForEach(FootnotePlacement.allCases) { Text($0.label).tag($0) }
            }
        }

        CommandMenu("Navigate") {
            Button("Next Tab") { workspace.cycleTab(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { workspace.cycleTab(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            Button("Move Tab Left") { workspace.moveActiveTab(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .control])
            Button("Move Tab Right") { workspace.moveActiveTab(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .control])
            Divider()
            ForEach(1...9, id: \.self) { n in
                Button("Tab \(n)") { workspace.selectTab(at: n - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
        }
    }
}
