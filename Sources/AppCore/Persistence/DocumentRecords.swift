import Foundation

/// §9.1's store, and §9.2's resolution.
public final class DocumentRecords {
    public private(set) var records: [DocumentRecord] = []
    private let store: AppStore
    private let probe: FileProbe
    private let lock = NSLock()

    /// §9.2: beyond this, records are pruned LRU.
    public static let capacity = 500

    public init(store: AppStore, probe: FileProbe = .disk) {
        self.store = store
        self.probe = probe
        records = store.read([DocumentRecord].self, from: store.documentsFile) ?? []
    }

    // MARK: - §9.2 Resolution

    /// What resolving an opened file concluded. The distinction matters:
    /// a rename reassigns the existing record, a copy clones it, and blurring
    /// the two lets a duplicated template steal its original's settings.
    public enum Resolution: Equatable {
        case matchedPath(DocumentRecord)
        case renamed(DocumentRecord)
        case copied(from: UUID, DocumentRecord)
        case none
    }

    /// §9.2's resolution order, including the copy-versus-rename stat test.
    public func resolve(url: URL, text: String) -> Resolution {
        lock.lock(); defer { lock.unlock() }
        let key = url.canonicalKey

        // 1. Exact path match wins outright — no fingerprint needed.
        if let existing = records.first(where: { $0.url.canonicalKey == key }) {
            return .matchedPath(existing)
        }

        // 2. Best fingerprint match at or above threshold.
        let candidate = Fingerprint.compute(text)
        guard candidate.isMatchable else { return .none }
        let scored = records
            .filter { $0.fingerprint.isMatchable }
            .map { (record: $0, score: $0.fingerprint.containment(in: candidate)) }
            .filter { $0.score >= Fingerprint.threshold }
            // Ties broken by most recently opened (§9.2).
            .sorted { ($0.score, $0.record.lastOpened) > ($1.score, $1.record.lastOpened) }
        guard let best = scored.first else { return .none }

        // The copy test. A rename and a copy match a record equally well, so
        // the *stored path* is what tells them apart.
        let storedURL = best.record.url
        if probe.exists(storedURL) {
            // The original is still there. Whether or not it still matches its
            // own record, the opened file is a copy: cloning never strips
            // settings from a file that still exists, and a stored path that
            // no longer matches is the ordinary result of an external edit
            // (§9.3), not evidence that the file is gone.
            var clone = best.record
            clone.id = UUID()
            clone.path = url.path
            clone.fingerprint = candidate
            clone.lineCount = Self.lineCount(text)
            clone.lastOpened = Date()
            return .copied(from: best.record.id, clone)
        }
        // Nothing at the stored path: this is the same document, renamed.
        var moved = best.record
        moved.path = url.path
        moved.fingerprint = candidate
        moved.lineCount = Self.lineCount(text)
        moved.lastOpened = Date()
        return .renamed(moved)
    }

    /// Resolves and commits in one step: the caller gets the record that now
    /// belongs to this file, with the store already updated.
    @discardableResult
    public func adopt(url: URL, text: String) -> DocumentRecord? {
        switch resolve(url: url, text: text) {
        case .matchedPath(let record):
            return refresh(record.id, url: url, text: text)
        case .renamed(let record), .copied(_, let record):
            upsert(record)
            return record
        case .none:
            return nil
        }
    }

    // MARK: - Mutation

    public func record(id: UUID) -> DocumentRecord? {
        lock.lock(); defer { lock.unlock() }
        return records.first { $0.id == id }
    }

    public func record(forPath url: URL) -> DocumentRecord? {
        lock.lock(); defer { lock.unlock() }
        let key = url.canonicalKey
        return records.first { $0.url.canonicalKey == key }
    }

    public func upsert(_ record: DocumentRecord) {
        lock.lock()
        displaceLocked(claimants: record.url, except: record.id)
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        prune()
        lock.unlock()
        persist()
    }

    /// §9.2's step 3 — "and a new record is created on first override" — and
    /// §9.6's first save are the same operation: the record that owns this
    /// path, made if the path has none.
    ///
    /// **One record per canonical path is an invariant of this type**, not of
    /// its callers. Creation used to mint a UUID unconditionally, so a Save As
    /// over a file that already had a record left two records claiming one
    /// path; `record(forPath:)` answers with the first, and the reopened file
    /// then came back with the settings of the document it had replaced.
    ///
    /// `preferring` is the record the tab already holds. It follows the tab to
    /// the new path (§9.6), displacing whatever claimed that path before — the
    /// document there has just been overwritten.
    ///
    /// `refreshingFingerprint` is false where `text` is not what is on disk.
    /// §9.2 refreshes a fingerprint on open and on save; a setting changed over
    /// an unsaved buffer is neither. A record being created has no fingerprint
    /// to keep, so it takes one from `text` regardless.
    @discardableResult
    public func claim(
        url: URL,
        text: String,
        overrides: [String: SettingValue],
        preferring id: UUID? = nil,
        refreshingFingerprint: Bool = true
    ) -> DocumentRecord {
        lock.lock()
        let key = url.canonicalKey
        var record = id.flatMap({ wanted in records.first { $0.id == wanted } })
            ?? records.first { $0.url.canonicalKey == key }
            ?? DocumentRecord(
                path: url.path,
                fingerprint: Fingerprint.compute(text),
                lineCount: Self.lineCount(text),
                lastOpened: Date()
            )
        displaceLocked(claimants: url, except: record.id)
        record.path = url.path
        record.lastOpened = Date()
        record.overrides = overrides
        if refreshingFingerprint {
            record.fingerprint = Fingerprint.compute(text)
            record.lineCount = Self.lineCount(text)
        }
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        prune()
        lock.unlock()
        persist()
        return record
    }

    /// §9.2: on open and on save the matched record's path, fingerprint and
    /// timestamp are refreshed — which is what keeps a file that is renamed
    /// *and* edited attached, as long as each change is seen once.
    @discardableResult
    public func refresh(_ id: UUID, url: URL, text: String) -> DocumentRecord? {
        guard let existing = record(id: id) else { return nil }
        return claim(url: url, text: text, overrides: existing.overrides, preferring: id)
    }

    /// The path invariant, applied at every mutation entry. Called with the
    /// lock held.
    private func displaceLocked(claimants url: URL, except id: UUID) {
        let key = url.canonicalKey
        records.removeAll { $0.url.canonicalKey == key && $0.id != id }
    }

    // MARK: - Housekeeping

    /// §9.2: LRU beyond 500, preferring records whose path is gone and which
    /// hold nothing worth keeping. Called with the lock held.
    private func prune() {
        guard records.count > Self.capacity else { return }
        let expendable = records.enumerated()
            .filter { $0.element.isEmpty && !probe.exists($0.element.url) }
            .map(\.offset)
        if !expendable.isEmpty {
            for offset in expendable.sorted(by: >) where records.count > Self.capacity {
                records.remove(at: offset)
            }
        }
        guard records.count > Self.capacity else { return }
        records.sort { $0.lastOpened > $1.lastOpened }
        records.removeLast(records.count - Self.capacity)
    }

    private func persist() {
        lock.lock()
        let snapshot = records
        lock.unlock()
        try? store.write(snapshot, to: store.documentsFile)
    }

    static func lineCount(_ text: String) -> Int {
        text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
    }
}
