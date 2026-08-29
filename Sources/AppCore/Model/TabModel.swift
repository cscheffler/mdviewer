import Foundation
import Observation

public enum ViewMode: String, Sendable, CaseIterable {
    case split, sourceOnly, previewOnly

    public var label: String {
        switch self {
        case .split: "Split"
        case .sourceOnly: "Source Only"
        case .previewOnly: "Preview Only"
        }
    }
}

/// One open document in the tab strip. Owns the render generation (§3.6):
/// each debounced render is stamped, a new edit increments it, and a result
/// arriving with a stale stamp is dropped so a slow render of an older
/// revision cannot morph the DOM backwards.
@MainActor
@Observable
public final class TabModel: Identifiable {
    public let id = UUID()
    public let document: Document
    public var viewMode: ViewMode = .split
    public var splitRatio: Double = 0.5
    public private(set) var renderGeneration: Int = 0

    public init(document: Document) {
        self.document = document
    }

    @discardableResult
    public func bumpRenderGeneration() -> Int {
        renderGeneration += 1
        return renderGeneration
    }

    public func isCurrent(generation: Int) -> Bool {
        generation == renderGeneration
    }

    public var title: String { document.displayName }
    public var isDirty: Bool { document.isDirty }
}
