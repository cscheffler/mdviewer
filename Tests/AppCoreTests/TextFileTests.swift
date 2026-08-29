import Foundation
import Testing
@testable import AppCore

@Suite("TextFile encoding and line endings")
struct TextFileTests {
    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-\(UUID().uuidString)-\(name)")
    }

    @Test("Line endings are detected")
    func detectsLineEndings() {
        #expect(LineEnding.detect(in: "a\nb") == .lf)
        #expect(LineEnding.detect(in: "a\r\nb") == .crlf)
        #expect(LineEnding.detect(in: "a\rb") == .cr)
        #expect(LineEnding.detect(in: "no breaks") == .lf)
    }

    @Test("Text is normalised to LF on load")
    func normalisesToLF() throws {
        let url = tempURL("crlf.md")
        try "one\r\ntwo\r\nthree".data(using: .utf8)!.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try TextFile.read(contentsOf: url)
        #expect(file.text == "one\ntwo\nthree")
        #expect(file.lineEnding == .crlf)
    }

    /// SPEC 3.1 / 9.3: saving an unmodified CRLF file must not rewrite every
    /// line of it.
    @Test("An unmodified CRLF file round-trips byte-identically")
    func crlfRoundTripsExactly() throws {
        let original = "alpha\r\nbeta\r\ngamma\r\n".data(using: .utf8)!
        let url = tempURL("round.md")
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try TextFile.read(contentsOf: url)
        #expect(file.encoded() == original)
    }

    @Test("A BOM is preserved")
    func preservesBOM() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append("hello".data(using: .utf8)!)
        let url = tempURL("bom.md")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try TextFile.read(contentsOf: url)
        #expect(file.hasBOM)
        #expect(file.text == "hello")
        #expect(file.encoded() == data)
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
}
