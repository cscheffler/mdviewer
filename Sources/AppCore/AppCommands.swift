import SwiftUI

/// Menu bar customisation. Attach with `.commands { AppCommands(model:) }`.
public struct AppCommands: Commands {
    private let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some Commands {
        // Replace the default "New" item with something meaningful.
        CommandGroup(replacing: .newItem) {
            Button("New Item") { model.addItem() }
                .keyboardShortcut("n", modifiers: .command)
        }

        CommandMenu("Item") {
            Button("Delete Selected") { model.deleteSelection() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(model.selection == nil)
        }
    }
}
