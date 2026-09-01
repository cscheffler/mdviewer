import SwiftUI

/// Every chord the menu bar claims (§11), as values rather than as source text.
///
/// Not tidiness. `ShortcutTests` used to parse this file for
/// `.keyboardShortcut(` and take the first quoted literal on the line — so
/// `KeyEquivalent(Character("\(n)"))` inside `ForEach(1...9)` folded all nine
/// tab chords into a single entry called `\(n)+command`, and ⌘1–⌘9, nine of the
/// app's most-used chords, were invisible to the collision checker that exists
/// to protect them. A collision is silent: AppKit gives the chord to one
/// command and the other simply stops working.
///
/// The obvious alternative — walking `NSApp.mainMenu` after the scene is built
/// — is not available to the test process: SwiftUI populates the main menu from
/// the `App` lifecycle, which `swift test` never runs, so `mainMenu` is nil
/// there. Declaring the chords once and using them at both ends is the nearest
/// thing that is a real value on both sides.
enum Shortcuts {
    static let new = KeyboardShortcut("n", modifiers: .command)
    static let open = KeyboardShortcut("o", modifiers: .command)
    static let closeTab = KeyboardShortcut("w", modifiers: .command)
    static let save = KeyboardShortcut("s", modifiers: .command)
    static let saveAs = KeyboardShortcut("s", modifiers: [.command, .shift])
    static let exportHTML = KeyboardShortcut("e", modifiers: [.command, .shift])
    static let print = KeyboardShortcut("p", modifiers: .command)
    static let window = KeyboardShortcut("0", modifiers: .command)
    static let find = KeyboardShortcut("f", modifiers: .command)
    static let findNext = KeyboardShortcut("g", modifiers: .command)
    static let findPrevious = KeyboardShortcut("g", modifiers: [.command, .shift])
    static let useSelectionForFind = KeyboardShortcut("e", modifiers: .command)
    static let focusOtherPane = KeyboardShortcut("\\", modifiers: [.option, .command])
    static let highlightTypography = KeyboardShortcut("h", modifiers: [.control, .command])
    static let fixTypography = KeyboardShortcut("t", modifiers: [.control, .command])
    static let fixAtCaret = KeyboardShortcut(.return, modifiers: [.control, .command])
    static let nextSuggestion = KeyboardShortcut("]", modifiers: [.control, .command])
    static let previousSuggestion = KeyboardShortcut("[", modifiers: [.control, .command])
    static let nextTab = KeyboardShortcut("]", modifiers: [.command, .shift])
    static let previousTab = KeyboardShortcut("[", modifiers: [.command, .shift])
    static let moveTabLeft = KeyboardShortcut("[", modifiers: [.command, .control, .shift])
    static let moveTabRight = KeyboardShortcut("]", modifiers: [.command, .control, .shift])

    /// ⌘1–⌘9 select a tab. Generated, which is exactly why the old checker
    /// could not see them.
    static func tab(_ index: Int) -> KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
    }

    /// Every chord above, with the command it belongs to. The generated ones
    /// are expanded here, so a checker sees nine tab chords and not one.
    static var all: [(command: String, chord: KeyboardShortcut)] {
        [("New", new), ("Open…", open), ("Close Tab", closeTab), ("Save", save),
         ("Save As…", saveAs), ("Export as HTML…", exportHTML), ("Print…", print),
         ("MDViewer Window", window), ("Find…", find), ("Find Next", findNext),
         ("Find Previous", findPrevious), ("Use Selection for Find", useSelectionForFind),
         ("Focus Other Pane", focusOtherPane), ("Highlight Typography", highlightTypography),
         ("Fix Typography…", fixTypography), ("Fix Suggestion at Caret", fixAtCaret),
         ("Next Suggestion", nextSuggestion), ("Previous Suggestion", previousSuggestion),
         ("Next Tab", nextTab), ("Previous Tab", previousTab),
         ("Move Tab Left", moveTabLeft), ("Move Tab Right", moveTabRight)]
            + (1...9).map { ("Tab \($0)", tab($0)) }
    }
}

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

    /// Whether anything in the window can answer `performTextFinderAction:`.
    /// Only `NSTextView` does, and Rendered Only has none on screen.
    private var canFind: Bool {
        workspace.activeTab != nil && settings.string("app.viewMode") != "renderedOnly"
    }

    public init(workspace: Workspace, settings: SettingsStore) {
        self.workspace = workspace
        self.settings = settings
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New") { DocumentActions.newDocument(in: workspace) }
                .keyboardShortcut(Shortcuts.new)
            Button("Open…") { DocumentActions.showOpenPanel(workspace) }
                .keyboardShortcut(Shortcuts.open)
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
            .keyboardShortcut(Shortcuts.closeTab)
            .disabled(workspace.activeTab == nil)

            Divider()

            Button("Save") {
                if let tab = workspace.activeTab { DocumentActions.save(tab, in: workspace) }
            }
            .keyboardShortcut(Shortcuts.save)
            .disabled(workspace.activeTab == nil)

            Button("Save As…") {
                if let tab = workspace.activeTab { DocumentActions.saveAs(tab, in: workspace) }
            }
            .keyboardShortcut(Shortcuts.saveAs)
            .disabled(workspace.activeTab == nil)

            Divider()

            // §10. Export and print both re-render offscreen at a fixed width,
            // so neither depends on the window the reader happens to have.
            Button("Export as HTML…") {
                if let tab = workspace.activeTab {
                    ExportActions.exportHTML(tab, settings: settings, in: workspace)
                }
            }
            .keyboardShortcut(Shortcuts.exportHTML)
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
            .keyboardShortcut(Shortcuts.print)
            .disabled(workspace.activeTab == nil)
        }

        // A `Window` scene contributes nothing to the Window menu, so with the
        // window closed there would be no keyboard route back to it — only
        // the Dock icon (§9.6).
        CommandGroup(after: .windowList) {
            Button("MDViewer Window") { MainWindow.present() }
                .keyboardShortcut(Shortcuts.window)
        }

        // §5's find bar has no other way to be opened: SwiftUI contributes no
        // Find menu, so ⌘F reached nothing at all.
        //
        // Disabled where nothing can service it. `FindCommands.perform` sends
        // `performTextFinderAction:` down the responder chain, and only
        // `NSTextView` answers — so in Rendered Only, where no text view
        // exists, ⌘F was an enabled menu item that did nothing at all, in the
        // mode a viewer-first app is most likely to be read in. **SPEC.md:726
        // states as fact that "⌘F in the preview routes to
        // `WKWebView.find(_:configuration:)`"; it does not, and no
        // `WKFindConfiguration` exists anywhere in the package.** Searching
        // rendered text is a real gap; a control that claims to be available
        // and is not is a worse one.
        CommandGroup(after: .textEditing) {
            Menu("Find") {
                Button("Find…") { FindCommands.perform(.showFindInterface) }
                    .keyboardShortcut(Shortcuts.find)
                Button("Find Next") { FindCommands.perform(.nextMatch) }
                    .keyboardShortcut(Shortcuts.findNext)
                Button("Find Previous") { FindCommands.perform(.previousMatch) }
                    .keyboardShortcut(Shortcuts.findPrevious)
                Button("Use Selection for Find") { FindCommands.perform(.setSearchString) }
                    .keyboardShortcut(Shortcuts.useSelectionForFind)
            }
            .disabled(!canFind)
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
                .keyboardShortcut(Shortcuts.focusOtherPane)
                .disabled(workspace.activeTab == nil)

            Divider()

            Toggle("Highlight Typography", isOn: Binding(
                get: { settings.flag("typography.highlight") },
                set: { settings.set("typography.highlight", .flag($0), scope: .global, for: nil) }
            ))
            .keyboardShortcut(Shortcuts.highlightTypography)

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
            .keyboardShortcut(Shortcuts.fixTypography)
            .disabled(workspace.activeTab == nil)

            Divider()

            Button("Fix Suggestion at Caret") {
                if let tab = workspace.activeTab {
                    _ = TypographyActions.fixAtCaret(tab, settings: settings)
                }
            }
            .keyboardShortcut(Shortcuts.fixAtCaret)
            .disabled(workspace.activeTab == nil)

            Button("Next Suggestion") {
                if let tab = workspace.activeTab {
                    _ = TypographyActions.moveToSuggestion(tab, settings: settings, forward: true)
                }
            }
            .keyboardShortcut(Shortcuts.nextSuggestion)
            .disabled(workspace.activeTab == nil)

            Button("Previous Suggestion") {
                if let tab = workspace.activeTab {
                    _ = TypographyActions.moveToSuggestion(tab, settings: settings, forward: false)
                }
            }
            .keyboardShortcut(Shortcuts.previousSuggestion)
            .disabled(workspace.activeTab == nil)
        }

        CommandMenu("Navigate") {
            Button("Next Tab") { workspace.cycleTab(by: 1) }
                .keyboardShortcut(Shortcuts.nextTab)
            Button("Previous Tab") { workspace.cycleTab(by: -1) }
                .keyboardShortcut(Shortcuts.previousTab)
            Divider()
            // Not ⌃⌘[ / ⌃⌘], which §6.5 spends on Previous/Next Suggestion.
            // Both pairs carried the same mask, and only one of them could
            // ever fire.
            Button("Move Tab Left") { workspace.moveActiveTab(by: -1) }
                .keyboardShortcut(Shortcuts.moveTabLeft)
            Button("Move Tab Right") { workspace.moveActiveTab(by: 1) }
                .keyboardShortcut(Shortcuts.moveTabRight)
            Divider()
            ForEach(1...9, id: \.self) { n in
                Button("Tab \(n)") { workspace.selectTab(at: n - 1) }
                    .keyboardShortcut(Shortcuts.tab(n))
            }
        }
    }
}
