import Foundation
import SwiftUI
import Testing
@testable import AppCore

/// §11's keyboard review, as a test rather than a reading.
///
/// Two commands sharing a chord is invisible: AppKit silently gives it to one
/// of them, and the other simply stops working. M8's review found ⌃⌘] taken by
/// both Next Suggestion and Move Tab Right that way.
///
/// This used to read `AppCommands.swift` as text and take the first quoted
/// literal on each `.keyboardShortcut(` line. That worked for the twenty-two
/// chords written out as literals and not at all for the nine that are not:
/// `KeyEquivalent(Character("\(n)"))` inside `ForEach(1...9)` has no quoted key
/// on the line, so ⌘1–⌘9 collapsed into a single entry named `\(n)+command` and
/// a new `.keyboardShortcut("3", modifiers: .command)` anywhere in the file
/// would not have been flagged. The chords are values now (`Shortcuts`), so the
/// collision check runs on what the menu is actually built from — with the
/// generated ones expanded — and the only thing still read as text is the
/// completeness guard below.
@Suite("Keyboard shortcuts (§11)")
struct ShortcutTests {
    /// A chord as a comparable key. Modifiers are an `OptionSet`, so order is
    /// already immaterial — `[.command, .shift]` and `[.shift, .command]` are
    /// one value, and a collision between them cannot hide behind the spelling.
    private static func chord(_ shortcut: KeyboardShortcut) -> String {
        var parts: [String] = []
        for (name, modifier) in [("control", EventModifiers.control), ("option", .option),
                                 ("shift", .shift), ("command", .command)]
        where shortcut.modifiers.contains(modifier) {
            parts.append(name)
        }
        return ([String(shortcut.key.character)] + parts).joined(separator: "+")
    }

    @Test("No two commands claim the same chord")
    func noCollisions() {
        var seen: [String: String] = [:]
        var collisions: [String] = []
        for (command, shortcut) in Shortcuts.all {
            let key = Self.chord(shortcut)
            if let first = seen[key] { collisions.append("\(key) — \(first) and \(command)") }
            seen[key] = command
        }
        #expect(collisions.isEmpty, "colliding shortcuts: \(collisions.joined(separator: "; "))")
    }

    /// The check is worth nothing if the table is not the whole menu bar.
    @Test("The table covers every chord, ⌘1–⌘9 included")
    func tableIsNotVacuous() {
        let chords = Set(Shortcuts.all.map { Self.chord($0.chord) })
        #expect(Shortcuts.all.count > 25, "only found \(Shortcuts.all.count)")
        #expect(chords.contains("s+command"), "⌘S is missing")
        // The nine the old parser folded into one.
        for n in 1...9 {
            #expect(chords.contains("\(n)+command"), "⌘\(n) is missing")
        }
    }

    /// The completeness guard, and the one thing here that is still a text
    /// search: a chord written inline at the call site would be outside the
    /// table and so outside `noCollisions`. Modelled on
    /// `PreviewStyleTests.everyVariableIsProbed`, which guards its own table
    /// the same way.
    ///
    /// Scoped to `AppCommands.swift` on purpose. The five `.keyboardShortcut`
    /// calls in `DocumentBanner`, `TypographyPopover` and `TypographySheet` are
    /// all `.defaultAction` / `.cancelAction` scoped to a presentation — ⏎ and
    /// ⎋ inside one sheet at a time — and folding them in would manufacture
    /// three collisions that do not exist.
    @Test("Every chord in the menu bar comes from the table")
    func everyCallSiteUsesTheTable() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: "Sources/AppCore/AppCommands.swift"),
            encoding: .utf8)
        var inline: [String] = []
        for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated() {
            let code = line.trimmingCharacters(in: .whitespaces)
            guard !code.hasPrefix("//"),            // the doc comment names it too
                  let range = line.range(of: ".keyboardShortcut(") else { continue }
            let body = line[range.upperBound...]
            guard !body.hasPrefix("Shortcuts.") else { continue }
            inline.append("line \(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
        }
        let listed = inline.joined(separator: "; ")
        #expect(inline.isEmpty, "chords declared at the call site, outside the check: \(listed)")
        #expect(source.contains(".keyboardShortcut(Shortcuts."), "no chords found at all")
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
