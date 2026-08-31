import Foundation

/// A settable value (§8.3–8.5).
///
/// Deliberately a small closed set rather than `Any`: settings are stored
/// sparsely, resolved by merging, written to JSON in M6 and turned into CSS,
/// and every one of those wants a type it can switch over.
public enum SettingValue: Codable, Equatable, Sendable {
    case number(Double)
    case flag(Bool)
    case text(String)
    case choice(String)
    /// Hex, so the same string survives into CSS and into the M6 store.
    case colour(String)

    public var number: Double? { if case .number(let v) = self { v } else { nil } }
    public var flag: Bool? { if case .flag(let v) = self { v } else { nil } }
    public var string: String? {
        switch self {
        case .text(let v), .choice(let v), .colour(let v): v
        default: nil
        }
    }
}

/// Which pane of the Settings window a setting belongs to, and — per §8.1 —
/// whether a document may override it at all.
public enum SettingGroup: String, CaseIterable, Sendable {
    case page, body, headings, code, lists, tables, quotes, callouts
    case links, images, maths, footnotes, rules
    case typography
    case editor, application

    /// §8.1: rendering settings are per-document overridable; editor and
    /// application settings are global only.
    public var isOverridable: Bool {
        // §6.2's rules are a property of how the reader writes, not of
        // one document, so typography joins editor and application as
        // global-only.
        self != .editor && self != .application && self != .typography
    }

    public var label: String {
        switch self {
        case .page: "Page"
        case .body: "Body Text"
        case .headings: "Headings"
        case .code: "Code"
        case .lists: "Lists"
        case .tables: "Tables"
        case .quotes: "Blockquotes"
        case .callouts: "Callouts"
        case .links: "Links"
        case .images: "Images"
        case .maths: "Maths"
        case .footnotes: "Footnotes"
        case .rules: "Rules"
        case .typography: "Typography"
        case .editor: "Editor"
        case .application: "Application"
        }
    }
}

/// How a setting reaches the preview.
public enum SettingEffect: Equatable, Sendable {
    /// A CSS custom property, applied with no re-render (§4.3).
    case variable(String, unit: String = "")
    /// One of §4.3's five that change the DOM: re-emit rather than restyle.
    case structural
    /// Editor or application settings, which never reach the page.
    case local
}

/// One row of the Settings window, and one entry in the store.
public struct SettingDefinition: Sendable {
    public let key: String
    public let group: SettingGroup
    public let label: String
    public let value: SettingValue      // the default
    public let effect: SettingEffect
    public let choices: [String]?
    /// §8.3: "the generated stack is shown and editable as free text for
    /// anything else". A closed picker cannot express a face the curated list
    /// does not name, and `SettingsCatalogue.stack(for:)` already passes an
    /// unknown string through — the window was the only thing refusing it.
    public let freeText: Bool
    public let range: ClosedRange<Double>?
    public let note: String?
    /// Non-nil when the setting is modelled but the feature that reads it has
    /// not shipped, naming the milestone that brings it. §8.3–8.5 is defined in
    /// full here, and the window would otherwise present a control that
    /// silently does nothing — worse than one that says why it is off.
    public let unavailable: String?

    init(
        _ key: String, _ group: SettingGroup, _ label: String, _ value: SettingValue,
        _ effect: SettingEffect, choices: [String]? = nil, freeText: Bool = false,
        range: ClosedRange<Double>? = nil, note: String? = nil,
        unavailable: String? = nil
    ) {
        self.key = key
        self.group = group
        self.label = label
        self.value = value
        self.effect = effect
        self.choices = choices
        self.freeText = freeText
        self.range = range
        self.note = note
        self.unavailable = unavailable
    }

    public var isStructural: Bool { effect == .structural }
}
