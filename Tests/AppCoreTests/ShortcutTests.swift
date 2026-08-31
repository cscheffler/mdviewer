import Foundation
import Testing
@testable import AppCore

/// §11's keyboard review, as a test rather than a reading.
///
/// Two commands sharing a chord is invisible: AppKit silently gives it to one
/// of them, and the other simply stops working. M8's review found ⌃⌘] taken by
/// both Next Suggestion and Move Tab Right that way.
@Suite("Keyboard shortcuts (§11)")
struct ShortcutTests {
    /// Parsed from the source, because the shortcuts live in a `Commands`
    /// builder that cannot be enumerated at runtime.
    static func declared() throws -> [(chord: String, line: Int)] {
        let source = try String(
            contentsOf: URL(fileURLWithPath: "Sources/AppCore/AppCommands.swift"),
            encoding: .utf8)
        var found: [(String, Int)] = []
        for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard let range = line.range(of: ".keyboardShortcut(") else { continue }
            let body = String(line[range.upperBound...])

            // The key comes first and may itself be a bracket — `"["` and `"]"`
            // are real shortcuts here. Splitting on punctuation folded both to
            // the empty string and reported three collisions that do not exist,
            // so the key is taken as the first quoted literal instead.
            let key: String
            if let open = body.firstIndex(of: "\""),
               let close = body[body.index(after: open)...].firstIndex(of: "\"") {
                key = String(body[body.index(after: open)..<close])
            } else if let marker = body.range(of: "modifiers:") {
                key = String(body[..<marker.lowerBound])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            } else {
                key = String(body.prefix(while: { $0 != ")" }))
            }

            // Modifiers are order-independent, so they are sorted before
            // comparison: `[.command, .shift]` and `[.shift, .command]` are one
            // chord, and a collision between them would otherwise go unseen.
            var modifiers: [String] = []
            if let marker = body.range(of: "modifiers:") {
                let tail = body[marker.upperBound...]
                for token in ["command", "shift", "option", "control"]
                where tail.contains(".\(token)") {
                    modifiers.append(token)
                }
            }
            found.append((([key] + modifiers.sorted()).joined(separator: "+"), index + 1))
        }
        return found
    }

    @Test("No two commands claim the same chord")
    func noCollisions() throws {
        var seen: [String: Int] = [:]
        var collisions: [String] = []
        for entry in try Self.declared() {
            if let first = seen[entry.chord] {
                collisions.append("\(entry.chord) — lines \(first) and \(entry.line)")
            }
            seen[entry.chord] = entry.line
        }
        #expect(collisions.isEmpty, "colliding shortcuts: \(collisions.joined(separator: "; "))")
    }

    /// The test is worth nothing if it cannot see the shortcuts at all.
    @Test("The parser actually finds the shortcuts")
    func parserIsNotVacuous() throws {
        let declared = try Self.declared()
        #expect(declared.count > 15, "only found \(declared.count)")
        #expect(declared.contains { $0.chord.hasPrefix("s+") }, "⌘S was not found")
    }

    /// §11 asks for full keyboard operation. These are the four routes it
    /// names; a missing one is a feature reachable only by mouse.
    @Test("Every route §11 names has a command")
    func fullKeyboardOperation() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: "Sources/AppCore/AppCommands.swift"),
            encoding: .utf8)
        #expect(source.contains("Focus Other Pane"), "pane focus cycling")
        #expect(source.contains("View Mode"), "view-mode switching")
        #expect(source.contains("Next Tab"), "tab navigation")
        // Settings is contributed by the `Settings` scene, which gives ⌘, for
        // free — asserted at the scene rather than here.
    }
}
