import Testing
@testable import AppCore

// swift-testing (`import Testing`) ships with the toolchain — no dependency
// needed. Run with `make test`.

@MainActor
@Test("Adding an item selects it")
func addItemSelectsIt() {
    let model = AppModel(items: [])
    model.addItem()

    #expect(model.items.count == 1)
    #expect(model.selection == model.items.first?.id)
}

@MainActor
@Test("Deleting the selection falls back to the first remaining item")
func deleteSelectionFallsBack() {
    let model = AppModel()
    let first = model.items[0].id
    model.selection = first

    model.deleteSelection()

    #expect(model.items.count == 2)
    #expect(model.selection == model.items.first?.id)
    #expect(!model.items.contains { $0.id == first })
}

@MainActor
@Test("selectedItem resolves the current selection")
func selectedItemResolves() {
    let model = AppModel()
    model.selection = model.items[1].id

    #expect(model.selectedItem?.title == model.items[1].title)
}
