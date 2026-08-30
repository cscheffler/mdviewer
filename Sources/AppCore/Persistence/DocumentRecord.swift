import Foundation

/// §9.1's per-file record. One exists once a document has been saved or has
/// overridden a setting (§9.2's resolution step 3) — never for a file merely
/// opened and read.
public struct DocumentRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var path: String
    public var fingerprint: Fingerprint
    public var lineCount: Int
    public var lastOpened: Date
    /// Sparse, exactly as §8.1 holds them in memory: only the keys this
    /// document overrides, so it keeps tracking every global it does not.
    public var overrides: [String: SettingValue]
    /// §6.5's content-keyed ignores. Modelled here because the record is what
    /// persists them; M8 is what fills them in.
    public var ignoredSubstitutions: [IgnoredSubstitution]

    public init(
        id: UUID = UUID(),
        path: String,
        fingerprint: Fingerprint,
        lineCount: Int,
        lastOpened: Date,
        overrides: [String: SettingValue] = [:],
        ignoredSubstitutions: [IgnoredSubstitution] = []
    ) {
        self.id = id
        self.path = path
        self.fingerprint = fingerprint
        self.lineCount = lineCount
        self.lastOpened = lastOpened
        self.overrides = overrides
        self.ignoredSubstitutions = ignoredSubstitutions
    }

    public var url: URL { URL(fileURLWithPath: path) }

    /// §9.2 prunes records with no overrides first; this is what "empty" means.
    public var isEmpty: Bool { overrides.isEmpty && ignoredSubstitutions.isEmpty }
}

/// §6.5. Keyed by content rather than by offset so an ignore survives editing
/// elsewhere in the document.
public struct IgnoredSubstitution: Codable, Equatable, Sendable {
    public var rule: String
    public var char: String
    public var window: String

    public init(rule: String, char: String, window: String) {
        self.rule = rule
        self.char = char
        self.window = window
    }
}

/// Reads the filesystem on behalf of §9.2's copy test. A seam, because the test
/// is *about* what is on disk and a fake would test nothing — but injectable so
/// a unit test can drive the three branches without racing a real editor.
/// Only existence, because only existence is asked. §9.2 spells the copy test
/// out as three cases, but two of them — the stored path still matching its own
/// record, and the stored path no longer matching after an external edit — have
/// the *same* outcome, a clone. So whether the original still matches never
/// changes the answer, and reading its contents would be work done to reach a
/// conclusion already known.
public struct FileProbe: Sendable {
    public var exists: @Sendable (URL) -> Bool

    public init(exists: @escaping @Sendable (URL) -> Bool) {
        self.exists = exists
    }

    public static let disk = FileProbe(
        exists: { FileManager.default.fileExists(atPath: $0.path) }
    )
}
