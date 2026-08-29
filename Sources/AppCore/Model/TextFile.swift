import Foundation

/// How a file's lines were terminated on disk. Recorded on load and reproduced
/// on save so ⌘S never rewrites every line of a CRLF file (§3.1).
public enum LineEnding: String, Sendable, CaseIterable {
    case lf = "\n"
    case crlf = "\r\n"
    case cr = "\r"

    /// Whichever terminator appears first wins; a file with none is LF.
    static func detect(in raw: String) -> LineEnding {
        for ch in raw {
            if ch == "\r\n" { return .crlf }   // Swift treats CRLF as one Character
            if ch == "\n" { return .lf }
            if ch == "\r" { return .cr }
        }
        return .lf
    }
}

public enum TextFileError: Error, LocalizedError, Equatable {
    case notDecodableText(URL)

    public var errorDescription: String? {
        switch self {
        case .notDecodableText(let url):
            "“\(url.lastPathComponent)” isn’t readable as text."
        }
    }
}

/// A file's contents plus the details needed to write it back unchanged.
/// `text` is always normalised to LF; everything downstream of loading sees
/// LF only (§3.1).
public struct TextFile: Sendable, Equatable {
    public var text: String
    public var encoding: String.Encoding
    public var lineEnding: LineEnding
    public var hasBOM: Bool

    public init(
        text: String,
        encoding: String.Encoding = .utf8,
        lineEnding: LineEnding = .lf,
        hasBOM: Bool = false
    ) {
        self.text = text
        self.encoding = encoding
        self.lineEnding = lineEnding
        self.hasBOM = hasBOM
    }

    private static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    public static func read(contentsOf url: URL) throws -> TextFile {
        try decode(try Data(contentsOf: url), from: url)
    }

    static func decode(_ data: Data, from url: URL) throws -> TextFile {
        // A NUL byte anywhere is the classic binary signal, and must be
        // checked on the raw bytes: `0xFF 0xFE` reads as a UTF-16 BOM, so a
        // fallback decoder will happily turn binary into garbage text.
        guard !data.contains(0) else { throw TextFileError.notDecodableText(url) }

        var body = data
        var hasBOM = false
        if body.starts(with: utf8BOM) {
            body = body.dropFirst(utf8BOM.count)
            hasBOM = true
        }

        var encoding = String.Encoding.utf8
        var raw = String(data: body, encoding: .utf8)

        if raw == nil {
            // Fall back to a detected encoding rather than opening mojibake.
            var detected: NSString?
            let ns = NSString.stringEncoding(
                for: body, encodingOptions: nil, convertedString: &detected, usedLossyConversion: nil
            )
            if ns != 0, let detected {
                encoding = String.Encoding(rawValue: ns)
                raw = detected as String
            }
        }

        guard let raw else { throw TextFileError.notDecodableText(url) }

        let lineEnding = LineEnding.detect(in: raw)
        return TextFile(
            text: normaliseToLF(raw),
            encoding: encoding,
            lineEnding: lineEnding,
            hasBOM: hasBOM
        )
    }

    static func normaliseToLF(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
         .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Re-applies the original line endings and BOM.
    public func encoded() -> Data {
        let restored = lineEnding == .lf
            ? text
            : text.replacingOccurrences(of: "\n", with: lineEnding.rawValue)
        var out = hasBOM ? Self.utf8BOM : Data()
        out.append(restored.data(using: encoding, allowLossyConversion: true) ?? Data())
        return out
    }
}
