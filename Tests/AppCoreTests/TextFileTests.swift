import Foundation
import Testing
@testable import AppCore

@Suite("TextFile encoding and line endings")
struct TextFileTests {
    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-\(UUID().uuidString)-\(name)")
    }

    private func read(_ data: Data, _ name: String = "f.md") throws -> TextFile {
        let url = tempURL(name)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try TextFile.read(contentsOf: url)
    }

    // MARK: - Line endings

    @Test("Line endings are detected")
    func detectsLineEndings() {
        #expect(LineEndings.detect(in: "a\nb").dominant == .lf)
        #expect(LineEndings.detect(in: "a\r\nb").dominant == .crlf)
        #expect(LineEndings.detect(in: "a\rb").dominant == .cr)
        #expect(LineEndings.detect(in: "no breaks").dominant == .lf)
        #expect(LineEndings.detect(in: "a\nb").isUniform)
    }

    @Test("Text is normalised to LF on load")
    func normalisesToLF() throws {
        let file = try read("one\r\ntwo\r\nthree".data(using: .utf8)!)
        #expect(file.text == "one\ntwo\nthree")
        #expect(file.lineEndings.dominant == .crlf)
    }

    /// SPEC 3.1 / 9.3: saving an unmodified CRLF file must not rewrite every
    /// line of it.
    @Test("An unmodified CRLF file round-trips byte-identically")
    func crlfRoundTripsExactly() throws {
        let original = "alpha\r\nbeta\r\ngamma\r\n".data(using: .utf8)!
        #expect(try read(original).encoded() == original)
    }

    @Test("A lone-CR file round-trips byte-identically")
    func crRoundTripsExactly() throws {
        let original = "alpha\rbeta\rgamma\r".data(using: .utf8)!
        let file = try read(original)
        #expect(file.text == "alpha\nbeta\ngamma\n")
        #expect(file.lineEndings.dominant == .cr)
        #expect(try file.encoded() == original)
    }

    /// SPEC 3.1: a mixed file is the case where rewriting every line does the
    /// most damage, so its terminators are replayed rather than normalised.
    @Test("A mixed-line-ending file round-trips byte-identically")
    func mixedRoundTripsExactly() throws {
        let original = "a\r\nb\nc\r\n".data(using: .utf8)!
        let file = try read(original)
        #expect(file.text == "a\nb\nc\n")
        #expect(!file.lineEndings.isUniform)
        #expect(file.lineEndings.dominant == .crlf)
        #expect(try file.encoded() == original)
    }

    @Test("Lines typed after the recorded ones take the dominant ending")
    func newLinesTakeDominantEnding() throws {
        var file = try read("a\r\nb\nc\r\n".data(using: .utf8)!)
        file.text += "d\n"
        #expect(try file.encoded() == "a\r\nb\nc\r\nd\r\n".data(using: .utf8)!)
    }

    // MARK: - Encoding

    @Test("A UTF-8 BOM is preserved")
    func preservesBOM() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append("hello".data(using: .utf8)!)
        let file = try read(data)
        #expect(file.bom == .utf8)
        #expect(file.text == "hello")
        #expect(try file.encoded() == data)
    }

    /// SPEC 3.1 / 13: a UTF-16 file is half NUL bytes when its text is ASCII,
    /// so the binary heuristic has to run *after* the BOM check.
    @Test("UTF-16 files open and round-trip", arguments: [
        String.Encoding.utf16LittleEndian, .utf16BigEndian,
    ])
    func utf16RoundTrips(endian: String.Encoding) throws {
        let mark: ByteOrderMark = endian == .utf16LittleEndian ? .utf16LE : .utf16BE
        var data = mark.bytes
        data.append("# hello\nworld\n".data(using: endian)!)

        let file = try read(data)
        #expect(file.text == "# hello\nworld\n")
        #expect(file.encoding == endian)
        #expect(file.bom == mark)
        #expect(try file.encoded() == data)
    }

    @Test("A CRLF UTF-16 file round-trips too")
    func utf16CRLFRoundTrips() throws {
        var data = ByteOrderMark.utf16LE.bytes
        data.append("a\r\nb\r\n".data(using: .utf16LittleEndian)!)
        let file = try read(data)
        #expect(file.text == "a\nb\n")
        #expect(try file.encoded() == data)
    }

    @Test("Binary content is refused rather than opened as mojibake")
    func refusesBinary() throws {
        let url = tempURL("binary.md")
        try Data([0x00, 0x01, 0x02, 0xFF, 0xFE, 0x00]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: TextFileError.self) {
            _ = try TextFile.read(contentsOf: url)
        }
    }

    /// SPEC 3.1: the NUL heuristic alone is not enough. NSString's detector
    /// answers for any bytes at all — these come back as a legacy single-byte
    /// encoding with no lossy flag and no replacement characters.
    @Test("NUL-free binary is refused rather than opened as mojibake")
    func refusesNULFreeBinary() throws {
        var bytes = Data()
        var x: UInt8 = 0x83
        for _ in 0..<64 {
            x = x &* 7 &+ 0x9D
            bytes.append(x | 0x80)
        }
        #expect(!bytes.contains(0))

        let url = tempURL("high.md")
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: TextFileError.self) {
            _ = try TextFile.read(contentsOf: url)
        }
    }

    @Test("A Latin-1 file opens and round-trips")
    func latin1RoundTrips() throws {
        let original = "caf\u{E9} na\u{EF}ve\nsecond line\n".data(using: .isoLatin1)!
        let file = try read(original)
        #expect(file.text == "café naïve\nsecond line\n")
        #expect(try file.encoded() == original)
    }

    /// SPEC 3.1: a lossy write turns "café 😀" into "caf? ??", and the old
    /// `?? Data()` fallback truncated the document to zero bytes.
    @Test("An encode that cannot be lossless throws instead of mangling")
    func refusesLossyEncode() throws {
        let file = TextFile(text: "café 😀\n", encoding: .isoLatin1)
        #expect(throws: TextFileError.notEncodable(.isoLatin1)) {
            _ = try file.encoded()
        }
    }
}
