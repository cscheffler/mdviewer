import Foundation

/// How a file's lines were terminated on disk. Recorded on load and reproduced
/// on save so ⌘S never rewrites every line of a CRLF file (§3.1).
public enum LineEnding: String, Sendable, CaseIterable {
    case lf = "\n"
    case crlf = "\r\n"
    case cr = "\r"
}

/// The terminators a file actually used, in order.
///
/// A uniform file records only its style. A file with *mixed* terminators
/// records the whole sequence and replays it, because rewriting such a file to
/// one style on ⌘S would touch every line — exactly what §3.1 records line
/// endings to avoid, and exactly the files where it matters most.
public struct LineEndings: Sendable, Equatable {
    /// The style new lines get, and the only style a uniform file uses.
    public let dominant: LineEnding

    /// Empty when the file was uniform.
    private let sequence: [LineEnding]

    public var isUniform: Bool { sequence.isEmpty }

    public init(_ dominant: LineEnding = .lf) {
        self.dominant = dominant
        self.sequence = []
    }

    private init(dominant: LineEnding, sequence: [LineEnding]) {
        self.dominant = dominant
        self.sequence = sequence
    }

    static func detect(in raw: String) -> LineEndings {
        var sequence: [LineEnding] = []
        var counts: [LineEnding: Int] = [:]
        for character in raw {
            // Swift treats CRLF as one Character, so the three cases are
            // distinguishable without lookahead.
            let ending: LineEnding? = switch character {
            case "\r\n": .crlf
            case "\n": .lf
            case "\r": .cr
            default: nil
            }
            guard let ending else { continue }
            sequence.append(ending)
            counts[ending, default: 0] += 1
        }
        guard let first = sequence.first else { return LineEndings(.lf) }
        guard counts.count > 1 else { return LineEndings(first) }
        // Ties go to whichever appeared first, so a file that is half and half
        // still has a stable answer.
        let dominant = sequence.max { counts[$0]! < counts[$1]! } ?? first
        return LineEndings(dominant: dominant, sequence: sequence)
    }

    /// Re-applies the recorded terminators to LF-normalised text. Lines beyond
    /// the recorded sequence — anything the user has since typed — take the
    /// dominant style.
    func applied(to text: String) -> String {
        if isUniform && dominant == .lf { return text }
        let lines = text.components(separatedBy: "\n")
        guard lines.count > 1 else { return text }
        var out = lines[0]
        for index in 1..<lines.count {
            out += terminator(at: index - 1).rawValue
            out += lines[index]
        }
        return out
    }

    private func terminator(at index: Int) -> LineEnding {
        guard !isUniform, index < sequence.count else { return dominant }
        return sequence[index]
    }
}

/// A byte-order mark, recorded so ⌘S reproduces the one the file had rather
/// than substituting the platform's preferred form (§3.1).
public enum ByteOrderMark: String, Sendable, CaseIterable {
    case none, utf8, utf16BE, utf16LE, utf32BE, utf32LE

    var bytes: Data {
        switch self {
        case .none: Data()
        case .utf8: Data([0xEF, 0xBB, 0xBF])
        case .utf16BE: Data([0xFE, 0xFF])
        case .utf16LE: Data([0xFF, 0xFE])
        case .utf32BE: Data([0x00, 0x00, 0xFE, 0xFF])
        case .utf32LE: Data([0xFF, 0xFE, 0x00, 0x00])
        }
    }

    /// The encoding the mark declares. Endianness is explicit: `.utf16` writes
    /// a mark of its own choosing, which would not round-trip a big-endian file.
    var encoding: String.Encoding? {
        switch self {
        case .none: nil
        case .utf8: .utf8
        case .utf16BE: .utf16BigEndian
        case .utf16LE: .utf16LittleEndian
        case .utf32BE: .utf32BigEndian
        case .utf32LE: .utf32LittleEndian
        }
    }

    /// UTF-32LE is tested before UTF-16LE, whose mark is its first two bytes.
    static func detect(in data: Data) -> ByteOrderMark {
        for mark in [ByteOrderMark.utf32LE, .utf32BE, .utf8, .utf16BE, .utf16LE]
        where data.starts(with: mark.bytes) {
            return mark
        }
        return .none
    }
}

public enum TextFileError: Error, LocalizedError, Equatable {
    case notDecodableText(URL)
    case notEncodable(String.Encoding)

    public var errorDescription: String? {
        switch self {
        case .notDecodableText(let url):
            "“\(url.lastPathComponent)” isn’t readable as text."
        case .notEncodable(let encoding):
            "This document contains characters that \(Self.name(of: encoding)) can’t represent."
        }
    }

    static func name(of encoding: String.Encoding) -> String {
        String.localizedName(of: encoding)
    }
}

/// A file's contents plus the details needed to write it back unchanged.
/// `text` is always normalised to LF; everything downstream of loading sees
/// LF only (§3.1).
public struct TextFile: Sendable, Equatable {
    public var text: String
    public var encoding: String.Encoding
    public var lineEndings: LineEndings
    public var bom: ByteOrderMark

    public init(
        text: String,
        encoding: String.Encoding = .utf8,
        lineEndings: LineEndings = LineEndings(),
        bom: ByteOrderMark = .none
    ) {
        self.text = text
        self.encoding = encoding
        self.lineEndings = lineEndings
        self.bom = bom
    }

    public static func read(contentsOf url: URL) throws -> TextFile {
        try decode(try Data(contentsOf: url), from: url)
    }

    static func decode(_ data: Data, from url: URL) throws -> TextFile {
        // The BOM is read first and is conclusive. It has to come before the
        // NUL heuristic below, because half of a UTF-16 file's bytes are NUL
        // when its text is ASCII — a raw NUL scan refuses such a file outright.
        let bom = ByteOrderMark.detect(in: data)
        let body = data.dropFirst(bom.bytes.count)

        if let declared = bom.encoding {
            guard let raw = String(data: body, encoding: declared) else {
                throw TextFileError.notDecodableText(url)
            }
            return decoded(raw, encoding: declared, bom: bom)
        }

        // No BOM: 8-bit territory, where a NUL byte is the classic binary
        // signal.
        guard !body.contains(0) else { throw TextFileError.notDecodableText(url) }

        if let raw = String(data: body, encoding: .utf8) {
            return decoded(raw, encoding: .utf8, bom: .none)
        }
        guard let (raw, encoding) = detect(in: body) else {
            throw TextFileError.notDecodableText(url)
        }
        return decoded(raw, encoding: encoding, bom: .none)
    }

    private static func decoded(
        _ raw: String,
        encoding: String.Encoding,
        bom: ByteOrderMark
    ) -> TextFile {
        TextFile(
            text: normaliseToLF(raw),
            encoding: encoding,
            lineEndings: LineEndings.detect(in: raw),
            bom: bom
        )
    }

    /// Falls back to a detected encoding rather than opening mojibake — but
    /// only when the result also looks like text.
    ///
    /// The detector answers for *any* byte sequence: verified, 64 random bytes
    /// in 0x80–0xFF come back as windows-1251 with `usedLossyConversion` false
    /// and not one replacement character, which is precisely the mojibake §3.1
    /// forbids. So the lossy flag is necessary but nowhere near sufficient.
    private static func detect(in body: Data) -> (String, String.Encoding)? {
        var converted: NSString?
        var lossy: ObjCBool = false
        let raw = NSString.stringEncoding(
            for: body,
            encodingOptions: nil,
            convertedString: &converted,
            usedLossyConversion: &lossy
        )
        guard raw != 0, !lossy.boolValue,
              let text = converted as String?, looksLikeText(text)
        else { return nil }
        return (text, String.Encoding(rawValue: raw))
    }

    /// Text has structure: line breaks, spaces, markdown punctuation — all
    /// ASCII, in any language. Binary pushed through a legacy single-byte
    /// encoding has none of it, and carries control characters instead.
    private static func looksLikeText(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        var ascii = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            switch scalar {
            case "\u{FFFD}": return false
            case "\t", "\n", "\r": ascii += 1
            case let s where s.value < 0x20 || s.value == 0x7F: return false
            case let s where s.value < 0x80: ascii += 1
            default: break
            }
        }
        return ascii * 20 >= total
    }

    static func normaliseToLF(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
         .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Re-applies the original line endings and BOM.
    ///
    /// The encode is lossless and throws when it cannot be: a lossy one writes
    /// `café 😀` to Latin-1 as `caf? ??`, and a failed one used to substitute
    /// empty `Data` — truncating the user's document to zero bytes (§9.3).
    public func encoded() throws -> Data {
        let restored = lineEndings.applied(to: text)
        guard let body = restored.data(using: encoding, allowLossyConversion: false) else {
            throw TextFileError.notEncodable(encoding)
        }
        var out = bom.bytes
        out.append(body)
        return out
    }
}
