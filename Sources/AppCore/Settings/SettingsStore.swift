import Foundation
import Observation

/// Which set of values an edit in the Settings window writes to (§8.2).
public enum SettingScope: Hashable, Sendable {
    case global
    case document
}

/// Global defaults plus the active document's sparse overrides (§8.1).
///
/// The two are never merged into one stored blob. A per-document record holds
/// *only the keys that document overrides*, so a later change to a global
/// default still reaches every document that never overrode it. Snapshotting
/// the effective values instead would freeze each document at the defaults
/// that happened to be current when it was first touched.
@MainActor
@Observable
public final class SettingsStore {
    /// Sparse over `SettingsCatalogue`: an absent key means "still the default".
    public private(set) var globals: [String: SettingValue] = [:]

    /// Which scope the window is editing. §8.2: opens on Global defaults.
    public var scope: SettingScope = .global

    private let defaults: UserDefaults
    private static let storageKey = "settings.globals"

    /// M5 keeps globals in `UserDefaults`; M6 moves them to the JSON store in
    /// §9 alongside the per-file records, which need a real file to live in.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode([String: SettingValue].self, from: data) {
            // Drop keys the catalogue no longer defines, so a renamed setting
            // cannot linger as an unreachable value.
            globals = stored.filter { SettingsCatalogue.byKey[$0.key] != nil }
        }
    }

    // MARK: - Reading

    public static func `default`(_ key: String) -> SettingValue {
        SettingsCatalogue.byKey[key]?.value ?? .flag(false)
    }

    public func global(_ key: String) -> SettingValue {
        globals[key] ?? Self.default(key)
    }

    /// The value that applies, given the document in front of the reader.
    public func effective(_ key: String, for tab: TabModel?) -> SettingValue {
        if let tab, isOverridable(key), let override = tab.settingOverrides[key] {
            return override
        }
        return global(key)
    }

    public func isOverridden(_ key: String, for tab: TabModel?) -> Bool {
        guard let tab, isOverridable(key) else { return false }
        return tab.settingOverrides[key] != nil
    }

    /// §8.1: editor and application settings have no per-document form. The
    /// window disables them under document scope rather than hiding them, so
    /// their absence is legible instead of looking like a missing feature.
    public func isOverridable(_ key: String) -> Bool {
        SettingsCatalogue.byKey[key]?.group.isOverridable ?? false
    }

    /// The whole resolved set, for the CSS mapping and for export.
    public func effectiveValues(for tab: TabModel?) -> [String: SettingValue] {
        var out: [String: SettingValue] = [:]
        for definition in SettingsCatalogue.all {
            out[definition.key] = effective(definition.key, for: tab)
        }
        return out
    }

    // MARK: - Writing

    public func set(_ key: String, _ value: SettingValue, scope: SettingScope, for tab: TabModel?) {
        switch scope {
        case .global:
            // Store even when it equals the default: an explicit choice that
            // matches today's default should survive a change to that default.
            globals[key] = value
            persist()
        case .document:
            guard let tab, isOverridable(key) else { return }
            tab.settingOverrides[key] = value
        }
    }

    /// The revert control beside an overridden row (§8.2): drop the override so
    /// the row inherits again, rather than writing the global's current value.
    public func revert(_ key: String, for tab: TabModel?) {
        tab?.settingOverrides.removeValue(forKey: key)
    }

    public func resetGlobal(_ key: String) {
        globals.removeValue(forKey: key)
        persist()
    }

    /// §8.2's "Reset document to global".
    public func resetDocument(_ tab: TabModel?) {
        tab?.settingOverrides.removeAll()
    }

    /// §8.2's "Save document settings as global defaults". Promotes only the
    /// keys this document actually overrode, then clears them — the values are
    /// unchanged on screen, but they are now everyone's.
    public func promoteDocumentToGlobal(_ tab: TabModel?) {
        guard let tab else { return }
        for (key, value) in tab.settingOverrides where isOverridable(key) {
            globals[key] = value
        }
        tab.settingOverrides.removeAll()
        persist()
    }

    public func resetAllGlobals() {
        globals.removeAll()
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(globals) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    // MARK: - Convenience for call sites that want a typed value

    public func number(_ key: String, for tab: TabModel? = nil) -> Double {
        effective(key, for: tab).number ?? Self.default(key).number ?? 0
    }

    public func flag(_ key: String, for tab: TabModel? = nil) -> Bool {
        effective(key, for: tab).flag ?? Self.default(key).flag ?? false
    }

    public func string(_ key: String, for tab: TabModel? = nil) -> String {
        effective(key, for: tab).string ?? Self.default(key).string ?? ""
    }
}
