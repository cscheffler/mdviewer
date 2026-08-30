import CryptoKit
import Foundation

/// §9.2's content fingerprint: what identifies a document when its path has
/// changed underneath us.
///
/// Path alone is fragile — files get renamed. Content alone is fragile — files
/// get edited. The record keeps both, and §9.2's resolution order tries the
/// path first and falls back to this.
public struct Fingerprint: Codable, Equatable, Sendable {
    /// Ordered and de-duplicated, per §9.2. Ordered because the JSON should be
    /// stable across writes; the matching itself is set containment.
    public let hashes: [String]

    public init(hashes: [String]) { self.hashes = hashes }

    /// Trim each line, drop the empty ones, hash each with SHA-256 truncated to
    /// 64 bits, and keep the first 400 **distinct** hashes.
    ///
    /// De-duplicating before the cap, rather than after as §9.2's sentence
    /// reads: a 900-line document whose first 400 lines are 400 repeats of one
    /// table row yields a single hash the spec's way, which fails `isMatchable`
    /// and leaves the file permanently unmatchable. Measured against the worst
    /// real case in this repo, SPEC.md, the two orderings differ by 13 hashes
    /// out of 400 — 3.25%, against an 0.80 threshold.
    ///
    /// Trimming is what makes a re-indented file still match itself, and
    /// dropping empty lines stops a document's blank lines — which every
    /// document shares — from being most of its identity.
    public static func compute(_ text: String) -> Fingerprint {
        var seen = Set<String>()
        var ordered: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let hash = hash64(trimmed)
            if seen.insert(hash).inserted {
                ordered.append(hash)
                if ordered.count == limit { break }
            }
        }
        return Fingerprint(hashes: ordered)
    }

    static let limit = 400

    /// §9.2: below this there is too little signal, and a false positive across
    /// two stub files is worse than failing to match.
    public static let minimumDistinctLines = 5

    public var isMatchable: Bool { hashes.count >= Self.minimumDistinctLines }

    /// §9.2: containment against the *stored* set, not Jaccard.
    ///
    /// Appending a large section to a document leaves every stored line still
    /// present, so containment stays 1.0 and the settings survive. Jaccard
    /// would fall below threshold on exactly that ordinary edit and lose them.
    public func containment(in candidate: Fingerprint) -> Double {
        guard !hashes.isEmpty else { return 0 }
        let other = Set(candidate.hashes)
        let shared = hashes.reduce(into: 0) { count, hash in
            if other.contains(hash) { count += 1 }
        }
        return Double(shared) / Double(hashes.count)
    }

    public static let threshold = 0.80

    public func matches(_ candidate: Fingerprint) -> Bool {
        isMatchable && candidate.isMatchable && containment(in: candidate) >= Self.threshold
    }

    private static func hash64(_ line: String) -> String {
        var digest = SHA256()
        digest.update(data: Data(line.utf8))
        // Truncated to 64 bits: the first eight bytes of the digest, as hex.
        return digest.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
