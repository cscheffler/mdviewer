import Foundation

/// Where footnote definitions appear (§3.5). The one rendering setting that
/// changes the DOM rather than a CSS variable, so it takes §4.2's structural
/// path. M5 folds it into the settings model; until then it lives in
/// `UserDefaults` so all three modes can be exercised.
public enum FootnotePlacement: String, Sendable, CaseIterable, Identifiable {
    case endOfDocument
    case afterBlock
    case margin

    public static let defaultsKey = "footnotePlacement"
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .endOfDocument: "End of Document"
        case .afterBlock: "After the Block"
        case .margin: "In the Margin"
        }
    }
}
