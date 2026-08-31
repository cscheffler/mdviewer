import Foundation

extension SettingsStore {
    /// §6.2's per-rule toggles, read out of the settings store.
    public var typographyRules: TypographyRules {
        var actions: [TypographyRule: RuleAction] = [:]
        for rule in TypographyRule.allCases {
            let raw = string("typography.\(rule.rawValue)")
            actions[rule] = RuleAction(rawValue: raw) ?? TypographyRules.defaults[rule] ?? .off
        }
        return TypographyRules(actions: actions)
    }

    /// §6.4's remembered choice between the two behaviours.
    public var confirmsEachSubstitution: Bool {
        string("typography.confirmEach") == "confirm"
    }

    public var highlightsTypography: Bool { flag("typography.highlight") }
}
