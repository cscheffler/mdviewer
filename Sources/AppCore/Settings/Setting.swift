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

    /// What the settings window will actually store for a typed or dragged
    /// number. Sliders over integral ranges should not produce 599.7 for a font
    /// weight, so a wide range rounds and a narrow one keeps two places.
    ///
    /// On `SettingDefinition` rather than inside the control, because
    /// `NumberEdit` — the rule that decides whether the reader *edited*
    /// anything — has to ask the same question, and §13 has to be able to ask
    /// it of all 49 numeric settings without a window on screen.
    public func constrained(_ n: Double) -> Double {
        guard let range else { return n }
        let bounded = min(max(n, range.lowerBound), range.upperBound)
        return range.upperBound - range.lowerBound >= 20
            ? bounded.rounded()
            : (bounded * 100).rounded() / 100
    }
}

/// Whether what is in a number field counts as an edit, and what to write.
///
/// Pulled out of the view so §13 can reach it. It is the only thing standing
/// between "the reader opened a pane" and "the reader created a per-document
/// override" (§8.2), and it got that wrong: seeding the field writes the
/// default as text, and comparing the *constrained* reading of that text
/// against the value made `footnotes.marginWidth` — 13.5 in a range of 6…30,
/// the only non-integral default wide enough to round — look like a change to
/// 14. Verified twice from a clean store on HEAD 2d34b11: clicking "Footnotes"
/// in the sidebar and nothing else created `{"footnotes.marginWidth": 14}`,
/// and under document scope created `documents.json` with it.
public enum NumberEdit {
    /// While typing: out of range is not yet an edit, since a reader on their
    /// way to 18 passes through 1.
    public static func typing(
        _ text: String, current: Double, definition: SettingDefinition
    ) -> Double? {
        guard let typed = Double(text), definition.range?.contains(typed) ?? true else { return nil }
        return blurring(typed, current: current, definition: definition)
    }

    /// On blur or Return, where an out-of-range value is clamped rather than
    /// ignored. Nothing is written unless the number itself moved — comparing
    /// only the constrained value is what made merely looking at a pane an
    /// edit.
    public static func blurring(
        _ typed: Double, current: Double, definition: SettingDefinition
    ) -> Double? {
        let clamped = definition.constrained(typed)
        guard typed != current, clamped != current else { return nil }
        return clamped
    }
}
