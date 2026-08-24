import Foundation
import Observation

/// A single row of sample content. Replace with your app's real model.
public struct Item: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var title: String
    public var detail: String

    public init(id: UUID = UUID(), title: String, detail: String) {
        self.id = id
        self.title = title
        self.detail = detail
    }
}

/// App-wide state. `@Observable` means SwiftUI views re-render on mutation
/// without any `@Published` boilerplate.
///
/// `@MainActor` is deliberate: under Swift 6 strict concurrency this is what
/// lets views touch the model without `await`. Do slow work in a detached
/// `Task`, then hop back here to assign the result.
@MainActor
@Observable
public final class AppModel {
    public var items: [Item]
    public var selection: Item.ID?

    public init(items: [Item] = Item.samples) {
        self.items = items
        self.selection = items.first?.id
    }

    public var selectedItem: Item? {
        guard let selection else { return nil }
        return items.first { $0.id == selection }
    }

    public func addItem() {
        let new = Item(title: "Untitled \(items.count + 1)", detail: "")
        items.append(new)
        selection = new.id
    }

    public func deleteSelection() {
        guard let selection else { return }
        items.removeAll { $0.id == selection }
        self.selection = items.first?.id
    }
}

extension Item {
    public static let samples: [Item] = [
        Item(title: "Welcome", detail: "Edit Sources/AppCore to build your app."),
        Item(title: "Second item", detail: "The sidebar is a NavigationSplitView."),
        Item(title: "Third item", detail: "Run `make test` to exercise AppCore."),
    ]
}
