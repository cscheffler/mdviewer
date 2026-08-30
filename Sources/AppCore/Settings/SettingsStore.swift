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

    private let storage: GlobalsStorage

    /// §9, once it has attached itself. A document's overrides live on its
    /// §9.1 record, and reaching `DocumentRecords` directly from here is what
    /// let this store decide a document had no record and drop the override on
    /// the floor. Which record a path owns, and when one comes into existence,
    /// is §9.2's business (`Persistence.overridesChanged`), not this type's.
    @ObservationIgnored public weak var persistence: Persistence?

    /// Where the global defaults live. `settings.json` in the real app; a
    /// `UserDefaults` suite or nothing at all in a test.
    ///
    /// Not `Sendable`: `UserDefaults` is not, and this is only ever touched
    /// from the main actor, which `SettingsStore` is isolated to.
    public struct GlobalsStorage {
        public var load: () -> [String: SettingValue]
        public var save: ([String: SettingValue]) -> Void

        public init(
            load: @escaping () -> [String: SettingValue],
            save: @escaping ([String: SettingValue]) -> Void
        ) {
            self.load = load
            self.save = save
        }

        /// A store with nothing behind it, for a test that has no interest
        /// in what reaches disk.
        public static var memory: GlobalsStorage {
            GlobalsStorage(load: { [:] }, save: { _ in })
        }

        /// §9: `settings.json`, written atomically like every other store file.
        public static func file(_ store: AppStore) -> GlobalsStorage {
            GlobalsStorage(
                load: { store.read([String: SettingValue].self, from: store.settingsFile) ?? [:] },
                save: { try? store.write($0, to: store.settingsFile) }
            )
        }

        static func userDefaults(_ defaults: UserDefaults) -> GlobalsStorage {
            let key = "settings.globals"
            return GlobalsStorage(
                load: {
                    guard let data = defaults.data(forKey: key) else { return [:] }
                    return (try? JSONDecoder().decode([String: SettingValue].self, from: data)) ?? [:]
                },
                save: { values in
                    guard let data = try? JSONEncoder().encode(values) else { return }
                    defaults.set(data, forKey: key)
                }
            )
        }
    }

    public init(storage: GlobalsStorage = .memory) {
        self.storage = storage
        // Drop keys the catalogue no longer defines, so a renamed setting
        // cannot linger as an unreachable value.
        globals = storage.load().filter { SettingsCatalogue.byKey[$0.key] != nil }
    }

    public convenience init(defaults: UserDefaults) {
        self.init(storage: .userDefaults(defaults))
    }

    public convenience init(store: AppStore) {
        self.init(storage: .file(store))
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
            persistOverrides(for: tab)
        }
    }

    /// The revert control beside an overridden row (§8.2): drop the override so
    /// the row inherits again, rather than writing the global's current value.
    public func revert(_ key: String, for tab: TabModel?) {
        tab?.settingOverrides.removeValue(forKey: key)
        persistOverrides(for: tab)
    }

    public func resetGlobal(_ key: String) {
        globals.removeValue(forKey: key)
        persist()
    }

    /// §8.2's "Reset document to global".
    public func resetDocument(_ tab: TabModel?) {
        tab?.settingOverrides.removeAll()
        persistOverrides(for: tab)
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
        persistOverrides(for: tab)
        persist()
    }

    public func resetAllGlobals() {
        globals.removeAll()
        persist()
    }

    private func persist() {
        storage.save(globals)
    }

    /// A document's overrides belong to its §9.1 record. Called after every
    /// document-scope change; §9.2's step 3 creates the record if this is the
    /// first override, so closing the tab cannot lose one.
    private func persistOverrides(for tab: TabModel?) {
        guard let tab else { return }
        persistence?.overridesChanged(tab)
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
