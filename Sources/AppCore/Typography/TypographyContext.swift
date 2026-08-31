import Foundation

/// §6.2: every character offset resolves to exactly one of these.
public enum TypographyContext: String, Sendable, CaseIterable, Codable {
    /// Paragraphs, headings, list items, table cells, blockquotes, footnote
    /// bodies — anywhere a reader reads sentences.
    case prose
    case linkTitle
    case referenceTitle
    case htmlAttribute
    case code
    case maths
    case frontMatter
    /// URLs, autolinks, wiki-link targets, footnote labels, callout tags.
    case address
    /// Thematic breaks, setext underlines, table delimiter rows, front-matter
    /// fences, list markers. §6.2 makes these inviolable and deliberately
    /// gives them no toggle: a `---` turned into `—` destroys the block.
    case structural
}

/// What a rule does by default (§6.2). Individually toggleable per rule.
public enum RuleAction: String, Sendable, CaseIterable, Codable {
    case auto, confirm, off
}

/// §6.3: how sure the tool is. Automatic mode applies only `high`; `low`
/// always surfaces for confirmation, in both modes.
public enum Confidence: String, Sendable, Codable {
    case high, low
}

/// The individual rules §6.2 says are separately toggleable. The identifier is
/// stored in §9.1's ignore records, so these strings are a persisted format.
public enum TypographyRule: String, Sendable, CaseIterable, Codable {
    case proseQuote = "prose-quote"
    case proseDash = "prose-dash"
    case titleQuote = "title-quote"
    case referenceQuote = "reference-quote"
    case attributeQuote = "attribute-quote"
    case codeQuote = "code-quote"
    case codeDash = "code-dash"
    case frontMatterQuote = "front-matter-quote"
    /// §6.3's optional pass, off by default so the tool never fights a
    /// deliberate choice.
    case normaliseCurly = "normalise-curly"

    public var label: String {
        switch self {
        case .proseQuote: "Curly quotes in prose"
        case .proseDash: "En and em dashes in prose"
        case .titleQuote: "Straight quotes in link titles"
        case .referenceQuote: "Straight quotes in reference definitions"
        case .attributeQuote: "Straight quotes in HTML attributes"
        case .codeQuote: "Straight quotes in code"
        case .codeDash: "Plain dashes in code"
        case .frontMatterQuote: "Straight quotes in front matter"
        case .normaliseCurly: "Normalise existing curly quotes"
        }
    }
}

/// §6.2's table, and nothing else. Kept as data so §13 can assert the whole
/// grid rather than the handful of rows a hand-written test would remember.
public struct TypographyRules: Sendable, Equatable {
    public var actions: [TypographyRule: RuleAction]

    public init(actions: [TypographyRule: RuleAction] = TypographyRules.defaults) {
        self.actions = actions
    }

    public static let defaults: [TypographyRule: RuleAction] = [
        .proseQuote: .auto,
        .proseDash: .auto,
        .titleQuote: .auto,
        .referenceQuote: .auto,
        .attributeQuote: .auto,
        // Curly quotes in pasted code are usually damage, but a string literal
        // may legitimately hold a typographic dash. Show it; do not rewrite it.
        .codeQuote: .confirm,
        .codeDash: .confirm,
        .frontMatterQuote: .confirm,
        // Off, so the tool never fights a deliberate choice (§6.3).
        .normaliseCurly: .off,
    ]

    public func action(for rule: TypographyRule) -> RuleAction {
        actions[rule] ?? Self.defaults[rule] ?? .off
    }

    // MARK: - §6.2's grid

    /// Which rule governs quotes in this context, if any.
    public static func quoteRule(for context: TypographyContext) -> TypographyRule? {
        switch context {
        case .prose: .proseQuote
        case .linkTitle: .titleQuote
        case .referenceTitle: .referenceQuote
        case .htmlAttribute: .attributeQuote
        case .code: .codeQuote
        case .frontMatter: .frontMatterQuote
        // Maths gives ` and ' their own meanings; an address is a machine
        // string; structural text is inviolable.
        case .maths, .address, .structural: nil
        }
    }

    public static func dashRule(for context: TypographyContext) -> TypographyRule? {
        switch context {
        case .prose: .proseDash
        case .code: .codeDash
        // §6.2 leaves dashes untouched everywhere else, and *never* touches
        // them in a structural position.
        case .linkTitle, .referenceTitle, .htmlAttribute,
             .maths, .frontMatter, .address, .structural: nil
        }
    }

    /// Which way quotes go. Prose wants typographic quotes; everything else
    /// that is touched at all wants the straight ones markdown and embedded
    /// languages parse.
    public static func wantsCurlyQuotes(_ context: TypographyContext) -> Bool {
        context == .prose
    }
}
