import Foundation
import Observation

/// One open document in the tab strip, plus the view state that must survive
/// a tab switch (§2.4). The panes are built once and rebound, so the caret and
/// both scroll positions are restored from here rather than lost.
@MainActor
@Observable
public final class TabModel: Identifiable {
    public let id = UUID()
    public let document: Document

    public var selectedRange = NSRange(location: 0, length: 0)
    public var editorScroll: Double = 0
    public var previewScroll: Double = 0

    public init(document: Document) {
        self.document = document
    }

    public var title: String { document.displayName }
    public var isDirty: Bool { document.isDirty }
}
