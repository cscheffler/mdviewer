import SwiftUI

/// Menu bar (§9.3). Attach with `.commands { AppCommands(workspace:) }`.
public struct AppCommands: Commands {
    private let workspace: Workspace
    private let settings: SettingsStore

    /// §3.5's three modes, kept in the View menu as a shortcut to the setting
    /// the Settings window now owns (§8.3).
    ///
    /// The menu moves whichever value the reader is actually looking at. It
    /// used to write `settings.scope` — the *Settings window's* selector, which
    /// nothing in the main window shows: with the window left on "This
    /// document" the menu created an invisible per-document override, and with
    /// it on "Global defaults" against a document that already overrode the
    /// placement it wrote a global the override shadows, so the checkmark
    /// snapped back and the preview did not move.
    private var footnoteBinding: Binding<FootnotePlacement> {
        Binding(
            get: {
                FootnotePlacement(
                    rawValue: settings.string("footnotes.placement", for: workspace.activeTab)
                ) ?? .endOfDocument
            },
            set: {
                let tab = workspace.activeTab
                let scope: SettingScope =
                    settings.isOverridden("footnotes.placement", for: tab) ? .document : .global
                settings.set("footnotes.placement", .choice($0.rawValue), scope: scope, for: tab)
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

            Divider()

            // §10. Export and print both re-render offscreen at a fixed width,
            // so neither depends on the window the reader happens to have.
            Button("Export as HTML…") {
                if let tab = workspace.activeTab {
                    ExportActions.exportHTML(tab, settings: settings, in: workspace)
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(workspace.activeTab == nil)

            Button("Copy as HTML") {
                if let tab = workspace.activeTab {
                    ExportActions.copyAsHTML(tab, settings: settings, in: workspace)
                }
            }
            .disabled(workspace.activeTab == nil)

            Button("Print…") {
                if let tab = workspace.activeTab {
                    ExportActions.print(tab, settings: settings, in: workspace)
                }
            }
            .keyboardShortcut("p", modifiers: .command)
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
            // §11's "full keyboard operation". ⌘1–9 already select tabs, so
            // the view modes take the option row rather than colliding.
            Picker("View Mode", selection: Binding(
                get: { settings.string("app.viewMode") },
                set: { settings.set("app.viewMode", .choice($0), scope: .global, for: nil) }
            )) {
                Text("Split").tag("split")
                Text("Source Only").tag("sourceOnly")
                Text("Rendered Only").tag("renderedOnly")
            }
            .pickerStyle(.inline)

            Button("Focus Other Pane") { workspace.activeTab?.focusOtherPane?() }
                .keyboardShortcut("\\", modifiers: [.option, .command])
                .disabled(workspace.activeTab == nil)

            Divider()

            Toggle("Highlight Typography", isOn: Binding(
                get: { settings.flag("typography.highlight") },
                set: { settings.set("typography.highlight", .flag($0), scope: .global, for: nil) }
            ))
            .keyboardShortcut("h", modifiers: [.control, .command])

            Picker("Footnotes", selection: footnoteBinding) {
                ForEach(FootnotePlacement.allCases) { Text($0.label).tag($0) }
            }
        }

        // §6.4 and §6.5. A menu of its own: SwiftUI contributes no Format
        // menu, and these are document-wide text actions rather than editing
        // commands, so they do not belong under Edit.
        CommandMenu("Format") {
            Button("Fix Typography…") {
                guard let tab = workspace.activeTab else { return }
                // §6.4: scope is the selection when there is one.
                let selection = tab.selectedRange
                let scope = selection.length > 0
                    ? selection.location..<(selection.location + selection.length)
                    : nil
                TypographyActions.fixTypography(tab, settings: settings,
                                                in: workspace, scope: scope)
            }
            .keyboardShortcut("t", modifiers: [.control, .command])
            .disabled(workspace.activeTab == nil)

            Divider()

            Button("Fix Suggestion at Caret") {
                if let tab = workspace.activeTab {
                    _ = TypographyActions.fixAtCaret(tab, settings: settings)
                }
            }
            .keyboardShortcut(.return, modifiers: [.control, .command])
            .disabled(workspace.activeTab == nil)

            Button("Next Suggestion") {
                if let tab = workspace.activeTab {
                    _ = TypographyActions.moveToSuggestion(tab, settings: settings, forward: true)
                }
            }
            .keyboardShortcut("]", modifiers: [.control, .command])
            .disabled(workspace.activeTab == nil)

            Button("Previous Suggestion") {
                if let tab = workspace.activeTab {
                    _ = TypographyActions.moveToSuggestion(tab, settings: settings, forward: false)
                }
            }
            .keyboardShortcut("[", modifiers: [.control, .command])
            .disabled(workspace.activeTab == nil)
        }

        CommandMenu("Navigate") {
            Button("Next Tab") { workspace.cycleTab(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { workspace.cycleTab(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            // Not ⌃⌘[ / ⌃⌘], which §6.5 spends on Previous/Next Suggestion.
            // Both pairs carried the same mask, and only one of them could
            // ever fire.
            Button("Move Tab Left") { workspace.moveActiveTab(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .control, .shift])
            Button("Move Tab Right") { workspace.moveActiveTab(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .control, .shift])
            Divider()
            ForEach(1...9, id: \.self) { n in
                Button("Tab \(n)") { workspace.selectTab(at: n - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
        }
    }
}
