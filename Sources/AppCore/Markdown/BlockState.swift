import Foundation

/// The block context a line *begins* in.
///
/// Computed once per document and consulted by every preprocessor step (§3.1),
/// so that a line shaped like front matter or a footnote definition inside a
/// fenced block is left alone. M3's highlighter and M8's typography classifier
/// consume the same states.
public enum BlockState: Equatable, Sendable {
    case none
    case frontMatter
    case fence(marker: Character, length: Int, indent: Int)
    case htmlBlock

    public var isNone: Bool { self == .none }
}

/// One line of source, with the UTF-8 byte range it occupies.
///
/// Byte ranges, not character ranges: cmark reports `SourceRange` columns as
/// UTF-8 byte offsets, so every offset in the pipeline is measured the same way
/// (§3.1).
public struct SourceLine: Sendable {
    public let number: Int              // 1-indexed
    public let byteRange: Range<Int>    // excludes the terminator
    public let text: String
    public let state: BlockState        // the state this line begins in
}

public enum LineScanner {
    /// Splits on LF — everything downstream of loading sees LF only (§3.1) —
    /// and labels each line with the block state it begins in.
    public static func scan(_ text: String) -> [SourceLine] {
        let bytes = Array(text.utf8)
        var lines: [SourceLine] = []
        var start = 0
        var raw: [(Range<Int>, String)] = []

        for index in 0...bytes.count where index == bytes.count || bytes[index] == 0x0A {
            let range = start..<index
            raw.append((range, String(decoding: bytes[range], as: UTF8.self)))
            start = index + 1
            if index == bytes.count { break }
        }
        // A trailing newline yields a final empty line. It is kept, so that
        // rejoining the lines reproduces the source byte for byte; cmark
        // ignores it.

        var state = BlockState.none
        var awaitingFrontMatterClose = false

        for (offset, entry) in raw.enumerated() {
            let number = offset + 1
            let text = entry.1
            let entryState = state
            lines.append(SourceLine(number: number, byteRange: entry.0, text: text, state: entryState))

            // Front matter can only open on line 1, and only as exactly "---".
            if number == 1, text == "---" {
                state = .frontMatter
                awaitingFrontMatterClose = true
                continue
            }
            if awaitingFrontMatterClose {
                if text == "---" || text == "..." {
                    state = .none
                    awaitingFrontMatterClose = false
                }
                continue
            }

            switch entryState {
            case .fence(let marker, let length, _):
                if closesFence(text, marker: marker, length: length) { state = .none }
            case .htmlBlock:
                if text.trimmingCharacters(in: .whitespaces).isEmpty { state = .none }
            case .none, .frontMatter:
                if let opened = opensFence(text) {
                    state = opened
                } else if opensHTMLBlock(text) {
                    state = .htmlBlock
                }
            }
        }
        return lines
    }

    /// Up to three spaces of indent, then three or more backticks or tildes.
    static func opensFence(_ line: String) -> BlockState? {
        let indent = line.prefix { $0 == " " }.count
        guard indent <= 3 else { return nil }
        let rest = line.dropFirst(indent)
        guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
        let length = rest.prefix { $0 == marker }.count
        guard length >= 3 else { return nil }
        // A backtick info string may not itself contain a backtick.
        if marker == "`", rest.dropFirst(length).contains("`") { return nil }
        return .fence(marker: marker, length: length, indent: indent)
    }

    static func closesFence(_ line: String, marker: Character, length: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.allSatisfy({ $0 == marker }) else { return false }
        return trimmed.count >= length
    }

    /// A pragmatic subset of CommonMark's HTML-block rules: enough to stop the
    /// preprocessor extracting from inside raw HTML.
    static func opensHTMLBlock(_ line: String) -> Bool {
        let trimmed = line.drop { $0 == " " }
        guard trimmed.first == "<" else { return false }
        let name = trimmed.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "/" || $0 == "!" }
        return !name.isEmpty
    }
}
