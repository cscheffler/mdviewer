import AppKit
import Foundation
import Testing
@testable import AppCore

/// Everything above `TypographyEngine`: §6.4's command and confirm walk,
/// §6.5's ignores and marks, and the undo they all depend on.
///
/// This is where the milestone's testing stopped — `TypographySession` and
/// `TypographyActions` appeared in no test at all — and six of eighteen
/// reviewed defects lived in the gap.

@MainActor
private func tab(_ text: String) -> TabModel {
    TabModel(document: Document(file: TextFile(text: text)))
}

@MainActor
private func plainSettings() -> SettingsStore {
    // No persistence behind it: the rules come from the §6.2 defaults, which is
    // what a reader who has changed nothing has.
    SettingsStore(store: AppStore(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("mdviewer-typography-\(UUID().uuidString)")))
}

@MainActor
@Suite("The substitution command (§6.4)")
struct TypographyCommandTests {
    /// §6.4 asks for "a *single* undoable action". There was no `registerUndo`
    /// anywhere in the package: every path went through `Document.replaceText`,
    /// a whole-buffer swap.
    @Test("A fix is one undoable action, and undo puts it back")
    func undoable() {
        // A dash *before* other substitutions, deliberately. The inverse edits
        // live in the new text, where everything after a `--` → `–` has moved
        // down one, and a fixture whose only length change is its last
        // substitution cannot tell a correct inverse from one that reuses the
        // forward offsets. That mistake shipped here and only showed up in the
        // running app: ⌘Z turned `"more" -- again.` into `""ore""———again..`.
        let source = "He said -- \"hello\" -- then \"goodbye\" -- and left.\n"
        let fixed = "He said \u{2013} \u{201C}hello\u{201D} \u{2013} then \u{201C}goodbye\u{201D} \u{2013} and left.\n"
        let model = tab(source)
        let settings = plainSettings()
        let workspace = Workspace()

        TypographyActions.fixTypography(model, settings: settings, in: workspace)
        #expect(model.document.text == fixed)
        #expect(model.document.undoManager.canUndo, "no undo was registered")

        model.document.undoManager.undo()
        #expect(model.document.text == source, "undo did not restore the text")
        // …and once, not per substitution.
        #expect(!model.document.undoManager.canUndo, "the fix cost more than one undo step")
        model.document.undoManager.redo()
        #expect(model.document.text == fixed, "redo did not reapply the fix")
        model.document.undoManager.undo()
        #expect(model.document.text == source, "the second undo drifted")
    }

    /// The caret used to end up at the end of the document, because the write
    /// replaced the whole buffer.
    @Test("The caret stays where the reader left it")
    func caretSurvives() {
        let model = tab("He said \"hello\" -- then he left the room.\n")
        // On "left", past both substitutions, so the shrinking dash moves it.
        let caret = (model.document.text as NSString).range(of: "left").location
        model.selectedRange = NSRange(location: caret, length: 0)

        TypographyActions.fixTypography(model, settings: plainSettings(), in: Workspace())
        let text = model.document.text as NSString
        #expect(model.selectedRange.location == caret - 1,
                "the caret did not follow the one-unit shrink of `--`")
        #expect(text.substring(from: model.selectedRange.location).hasPrefix("left the"),
                "the caret landed on \(text.substring(from: model.selectedRange.location).prefix(12).debugDescription)")
    }

    /// §6.4: scope is the selection when there is one. `tab.selectedRange` is
    /// what carries it, and the whole document is what happens when it is
    /// ignored.
    @Test("A selection scopes the command")
    func selectionScope() {
        let text = "First \"one\" here.\n\nSecond \"two\" here.\n"
        let model = tab(text)
        let second = (text as NSString).range(of: "Second \"two\" here.")
        TypographyActions.fixTypography(model, settings: plainSettings(), in: Workspace(),
                                        scope: second.location..<NSMaxRange(second))
        #expect(model.document.text == "First \"one\" here.\n\nSecond \u{201C}two\u{201D} here.\n",
                "the scope did not hold: \(model.document.text.debugDescription)")
    }

    /// §6.5's ⌃⌘⏎. The caret used to land *in front of* the character it had
    /// just replaced, so pressing it twice re-proposed the same occurrence.
    @Test("⌃⌘⏎ fixes the suggestion at the caret and steps past it")
    func fixAtCaret() {
        let model = tab("He said \"hello\" now.\n")
        let quote = (model.document.text as NSString).range(of: "\"").location
        model.selectedRange = NSRange(location: quote, length: 0)

        #expect(TypographyActions.fixAtCaret(model, settings: plainSettings()))
        #expect(model.document.text == "He said \u{201C}hello\" now.\n")
        #expect(model.selectedRange.location == quote + 1,
                "the caret stayed in front of the character it replaced")
        // The next press moves on rather than repeating.
        #expect(!TypographyActions.fixAtCaret(model, settings: plainSettings()))
    }

    /// §6.5's ⌃⌘] and ⌃⌘[. They computed a target and wrote it to a model
    /// property nothing read back, so the caret never moved; the hook the
    /// editor installs is what closes that loop.
    @Test("⌃⌘] and ⌃⌘[ walk the suggestions and move the caret")
    func moveToSuggestion() {
        let model = tab("A \"first\" and a \"second\" one.\n")
        var moved: [NSRange] = []
        model.document.editorHooks.select = { moved.append($0) }
        let settings = plainSettings()

        #expect(TypographyActions.moveToSuggestion(model, settings: settings, forward: true))
        let first = model.selectedRange.location
        #expect(TypographyActions.moveToSuggestion(model, settings: settings, forward: true))
        #expect(model.selectedRange.location > first)
        #expect(TypographyActions.moveToSuggestion(model, settings: settings, forward: false))
        #expect(model.selectedRange.location == first)
        #expect(moved.count == 3, "the text view was never told: \(moved)")
        #expect(moved.last?.location == first)
    }

    /// The whole-buffer write also left the text view's coalesced typing entry
    /// pointing past the end of a shortened buffer, and ⌘Z after typing then
    /// ⌃⌘T raised NSRangeException. Breaking the coalescing first is the fix,
    /// and it has to happen for every path that edits.
    @Test("The typing undo group is broken before a programmatic edit")
    func breaksUndoCoalescing() {
        let model = tab("He said \"hello\" -- then left.\n")
        var broken = 0
        model.document.editorHooks.breakUndoCoalescing = { broken += 1 }
        TypographyActions.fixTypography(model, settings: plainSettings(), in: Workspace())
        #expect(broken == 1, "the typing undo group was left open")
    }

    /// §6.4's summary, and the two kinds of "not applied" it has to tell apart.
    @Test("The summary counts what happened")
    func summary() {
        let quote = Substitution(range: 0..<1, replacement: "\u{201C}", original: "\"",
                                 rule: .proseQuote, context: .prose, confidence: .high)
        let dash = Substitution(range: 4..<6, replacement: "\u{2013}", original: "--",
                                rule: .proseDash, context: .prose, confidence: .high)
        #expect(TypographyEngine.summary([quote, dash], skipped: 4)
                == "2 changes: 1 quote, 1 dash. 4 skipped as ambiguous.")
        // In the confirm walk the reader skipped them; calling that ambiguous
        // says the tool was unsure when it was not.
        #expect(TypographyEngine.summary([quote], skipped: 2, skip: .chosen)
                == "1 change: 1 quote, 0 dashes. 2 skipped.")
        #expect(TypographyEngine.summary([], skipped: 0, blocked: 1)
                == "0 changes. 1 held back — applying it would have changed the document's structure.")
    }
}

@MainActor
@Suite("The confirm walk (§6.4)")
struct TypographySessionTests {
    private func session(_ text: String) -> TypographySession {
        let model = tab(text)
        return TypographySession(tab: model,
                                 substitutions: TypographyEngine.substitutions(in: text))
    }

    /// "Apply All Like This" used to end the walk outright and count every
    /// *unlike* candidate still ahead of it as skipped — reported as "skipped
    /// as ambiguous" though they were high-confidence and nobody had been
    /// asked. Choosing it on the first quote discarded every dash in the
    /// document.
    @Test("Apply All Like This leaves the unlike candidates pending")
    func applyAllLikeThis() {
        let walk = session("A \"quote\" and a dash -- here, then \"more\" and -- again.\n")
        let quotes = walk.pending.filter { $0.rule == .proseQuote }.count
        let dashes = walk.pending.filter { $0.rule == .proseDash }.count
        #expect(quotes == 4 && dashes == 2, "the fixture stopped covering both rules")
        #expect(walk.current?.rule == .proseQuote)

        walk.applyAllLikeThis()
        #expect(walk.applied.count == quotes)
        #expect(!walk.isFinished, "the walk ended instead of moving to the next unlike one")
        #expect(walk.current?.rule == .proseDash)
        #expect(walk.skipped == 0, "high-confidence dashes were counted as skipped")

        walk.skip()
        walk.apply()
        #expect(walk.isFinished)
        #expect(walk.applied.count == quotes + 1)
        #expect(walk.skipped == 1)
    }

    /// The doc comment on `commit` claimed "one undoable action" while the code
    /// swapped the whole buffer with no undo behind it.
    @Test("Committing the walk is one undoable action")
    func commitIsUndoable() {
        let walk = session("He said \"hello\" -- then left.\n")
        let before = walk.tab.document.text
        while !walk.isFinished { walk.apply() }
        let summary = walk.commit()

        #expect(walk.tab.document.text == "He said \u{201C}hello\u{201D} \u{2013} then left.\n")
        #expect(summary == "3 changes: 2 quotes, 1 dash.")
        #expect(walk.tab.document.undoManager.canUndo)
        walk.tab.document.undoManager.undo()
        #expect(walk.tab.document.text == before)
    }

    /// Everything the reader accepted has to reach the buffer, in whatever
    /// order they accepted it.
    ///
    /// "Apply All Like This" groups by rule, so `applied` comes out of the walk
    /// shuffled with respect to position — and the guard between the walk and
    /// the buffer took its input for sorted and dropped the rest. Measured in
    /// the running app: a walk that accepted eight changes committed five, and
    /// reported five as if that had been the whole of it.
    ///
    /// Two paragraphs, deliberately: the guard walks its regions and its
    /// substitutions in one pass, so a single-paragraph fixture has one region
    /// that swallows everything whatever order it arrives in, and cannot tell
    /// the two apart.
    @Test("Everything accepted out of order still reaches the buffer")
    func commitsOutOfOrderChoices() {
        let walk = session("A \"quote\" and a dash -- here.\n\nThen \"more\" and -- again.\n")
        let expected = TypographyEngine.applyAutomatic(to: walk.tab.document.text)
        // Quotes first, then the dashes: the order §6.4's button produces.
        walk.applyAllLikeThis()
        #expect(walk.current?.rule == .proseDash)
        walk.applyAllLikeThis()
        #expect(walk.isFinished)

        let summary = walk.commit()
        #expect(walk.tab.document.text == expected,
                "the walk committed \(walk.tab.document.text.debugDescription)")
        #expect(summary == "6 changes: 4 quotes, 2 dashes.", "reported \(summary)")
    }

    /// §6.5's Ignore, keyed by content so it survives the edits the walk itself
    /// is about to make.
    @Test("An ignore raised in the walk is keyed by content, not position")
    func ignoreIsContentKeyed() {
        let walk = session("He said \"hello\" -- then \"goodbye\" -- and left.\n")
        walk.ignoreInThisDocument()
        walk.apply()
        walk.apply()
        while !walk.isFinished { walk.apply() }
        _ = walk.commit()

        #expect(walk.newIgnores.count == 1)
        let ignore = walk.newIgnores[0]
        #expect(ignore.rule == TypographyRule.proseQuote.rawValue)
        #expect(ignore.char == "\"")
        // The key still matches the occurrence *after* the neighbouring dash
        // changed length, which is the whole point of §6.5's class-folding.
        let units = Array(walk.tab.document.text.utf16)
        let remaining = units.firstIndex(of: 0x22)!
        #expect(IgnoreKey.matches(ignore, rule: .proseQuote, character: "\"",
                                  in: units, at: remaining),
                "the ignore stopped matching once the document was edited")
    }

    /// The confirm walk holds absolute UTF-16 ranges for its whole life, and
    /// §9.3's watcher goes on firing while the sheet is up. Reproduced in the
    /// running app on HEAD 2d34b11: both panes reloaded to unrelated prose with
    /// the sheet still showing `Before: He said "hello" -- and left.`, and Done
    /// produced `Some ent"rely "n–lated prose…` reported as "3 changes".
    @Test("A walk whose document changed underneath it commits nothing")
    func staleWalkCommitsNothing() {
        let walk = session("He said \"hello\" -- and then left.\n")
        while !walk.isFinished { walk.apply() }
        #expect(walk.applied.count == 3, "the fixture stopped covering both rules")
        #expect(!walk.isStale)

        let replacement = "Some entirely unrelated prose with no punctuation issues here.\n"
        walk.tab.document.replaceText(replacement)
        #expect(walk.isStale, "the walk did not notice the buffer moving under it")

        let summary = walk.commit()
        #expect(walk.tab.document.text == replacement,
                "the walk wrote into text the reader never reviewed: \(walk.tab.document.text.debugDescription)")
        #expect(summary.contains("changed while the review was open"),
                "the summary claimed \(summary)")
    }

    /// Belt and braces under the staleness check above: nothing may be applied
    /// at a range that no longer holds the character it was computed from, by
    /// whichever route it arrives. `Document.perform` cannot make this check —
    /// a `TextEdit` carries no record of what it expected to replace.
    @Test("A substitution whose text has moved is not applied")
    func movedSubstitutionIsDropped() {
        let model = tab("He said \"hello\" and then left.\n")
        let stale = TypographyEngine.substitutions(in: model.document.text)
        #expect(stale.count == 2)

        // The same length, so every range is still in bounds — this is exactly
        // the case that corrupts rather than throws.
        let replacement = "Xx xxxx xxxxxxx xxx xxxx xxxxx\n"
        #expect(replacement.utf16.count == model.document.text.utf16.count)
        model.document.replaceText(replacement)

        #expect(TypographyActions.apply(stale, to: model, actionName: "Fix Typography") == false)
        #expect(model.document.text == replacement,
                "a stale range was applied: \(model.document.text.debugDescription)")
    }

    /// §6.5's popover shows the same before/after the walk does.
    @Test("A preview shows the occurrence in context")
    func preview() {
        let text = "He said \"hello\" now.\n"
        let substitution = TypographyEngine.substitutions(in: text)[0]
        let shown = TypographySession.preview(substitution, in: text, radius: 4)
        #expect(shown.before == "aid \"hell")
        #expect(shown.after == "aid \u{201C}hell")
    }
}

@MainActor
@Suite("Ignores in the §9.1 record (§6.5, §9.6)")
struct TypographyIgnorePersistenceTests {
    /// The record round trip: an ignore raised against a saved document reaches
    /// the store, comes back after a rebuild, and silences the occurrence.
    ///
    /// It never did. `remember` wrote to `tab.pendingIgnores` for every
    /// document with no record yet — which is every ordinary file that has
    /// overridden no setting, not just §9.6's untitled one — and nothing folded
    /// that list into a record.
    @Test("An ignore survives a rebuild of the record store")
    func recordRoundTrip() {
        let scratch = Scratch()
        let store = scratch.store
        let url = scratch.write("notes.md", "He said \"hello\" and \"goodbye\" too.\n")
        let wired = Wired(store: store)
        let model = wired.workspace.open(url)!
        #expect(model.recordID == nil, "the fixture stopped covering the no-record case")

        let candidate = TypographyActions.substitutions(for: model, settings: wired.settings)[0]
        TypographyActions.ignore(candidate, in: model, settings: wired.settings)

        // Back off disk, the way a relaunch reads it.
        let reread = DocumentRecords(store: store)
        let record = reread.record(forPath: url)
        #expect(record?.ignoredSubstitutions.count == 1,
                "the ignore never reached the store")
        #expect(record?.ignoredSubstitutions.first?.char == "\"")

        // …and the engine honours it, so the occurrence stops being proposed.
        let after = TypographyActions.substitutions(for: model, settings: wired.settings)
        #expect(after.count == TypographyEngine.substitutions(in: model.document.text).count - 1,
                "the stored ignore silenced nothing")
    }

    /// §9.6: an untitled document has no record until first save. The ignores
    /// waited on the tab, and the first save — the one moment the record they
    /// belong in comes into being — threw them away.
    @Test("An untitled document's ignores are folded in at first save")
    func untitledThenSave() {
        let scratch = Scratch()
        let store = scratch.store
        let wired = Wired(store: store)
        let model = wired.workspace.newDocument()
        model.document.replaceText("He said \"hello\" and \"goodbye\" too.\n", markingDirty: true)

        let candidate = TypographyActions.substitutions(for: model, settings: wired.settings)[0]
        TypographyActions.ignore(candidate, in: model, settings: wired.settings)
        #expect(model.pendingIgnores.count == 1, "an untitled document has nowhere else to put it")

        let url = scratch.root.appendingPathComponent("saved.md")
        #expect(wired.workspace.save(model, to: url))

        #expect(model.pendingIgnores.isEmpty, "the pending list was not cleared")
        let reread = DocumentRecords(store: store)
        #expect(reread.record(forPath: url)?.ignoredSubstitutions.count == 1,
                "the ignore was lost at the first save")
        // And it is not counted twice — once from the tab and once from the
        // record — which is what a fold that forgets to clear looks like.
        #expect(TypographyActions.ignores(for: model, in: wired.settings).count == 1)
    }
}

@MainActor
@Suite("Live marks in the editor (§6.5)")
struct LiveMarkPaintingTests {
    private let wide = NSRange(location: 0, length: Int.max / 2)

    private func marked(_ storage: NSTextStorage) -> [NSRange] {
        var found: [NSRange] = []
        storage.enumerateAttribute(LiveMarks.markKey, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            if value != nil { found.append(range) }
        }
        return found
    }

    private func painted(_ text: String, ignores: [IgnoredSubstitution] = []) -> Document {
        let document = Document(file: TextFile(text: text))
        document.highlighter.typographyRules = TypographyRules()
        document.highlighter.typographyIgnores = ignores
        document.highlighter.rebuild(document.storage, visible: wide)
        return document
    }

    /// §5.1 repaints the line above a setext underline as a heading, through
    /// `apply`, which uses `setAttributes` — replace, not merge. It wiped the
    /// marks §6.5 had painted on that same line one iteration earlier.
    @Test("A mark on a setext title survives the repaint")
    func setextTitleKeepsItsMarks() {
        let document = painted("A \"title\" here\n---\n\nBody.\n")
        let marks = marked(document.storage)
        #expect(marks.count == 2, "the title's marks were wiped by the repaint: \(marks)")
        for mark in marks { #expect(mark.location < 14, "a mark landed off the title line") }
        // …and the underline itself is never marked (§6.2's inviolable row).
        #expect(!marks.contains { $0.location >= 15 })
    }

    /// §6.5's ignore list was hard-coded empty in the mark pass, so an
    /// occurrence the reader had dismissed went on being marked.
    @Test("An ignored occurrence is not marked")
    func ignoresAreHonoured() {
        let text = "He said \"hello\" and later he said \"goodbye\" too.\n"
        let units = Array(text.utf16)
        let first = units.firstIndex(of: 0x22)!
        let ignore = IgnoreKey.make(rule: .proseQuote, character: "\"", in: units, at: first)

        let all = marked(painted(text).storage)
        let some = marked(painted(text, ignores: [ignore]).storage)
        #expect(some.count == all.count - 1, "the ignore silenced \(all.count - some.count) marks")
        #expect(!some.contains { $0.location == first }, "the ignored occurrence is still marked")
        // The key is the document's, not the line's: 16 characters either side
        // of an occurrence near a line edge reach into the neighbouring lines,
        // and a line-local key would not have matched.
        let across = "Preceding line of prose.\n" + text
        let acrossUnits = Array(across.utf16)
        let moved = acrossUnits.firstIndex(of: 0x22)!
        let key = IgnoreKey.make(rule: .proseQuote, character: "\"", in: acrossUnits, at: moved)
        let marks = marked(painted(across, ignores: [key]).storage)
        #expect(!marks.contains { $0.location == moved },
                "an ignore keyed across a line boundary stopped matching")
    }

    /// The marks ride §5.2's per-line entry state (§6.5), and that state now has
    /// to carry the container stack too: without it a fence opened inside a
    /// blockquote never opens and its contents are marked as prose.
    @Test("A fence inside a blockquote is not marked as prose")
    func fenceInsideAQuote() {
        let document = painted("> ```\n> let a = b -- c\n> ```\n")
        #expect(marked(document.storage).isEmpty,
                "code inside a quoted fence was marked under the prose rule")
        // The same text without the fence *is* marked, so the assertion above
        // is about the fence and not about the marks being off.
        #expect(!marked(painted("> let a = b -- c\n").storage).isEmpty)
    }

    /// A blank line carries state too: it closes a paragraph, and a blockquote
    /// with it. The mark pass has to advance the container state for one even
    /// though it can produce no mark — a pass that returned early on the empty
    /// line kept the paragraph open, and the `--` below it was then read as a
    /// setext underline and never marked. (Found by mutation, not by hand.)
    @Test("A blank line still advances the container state")
    func blankLinesAdvanceState() {
        // With the blank line seen, `--` opens no heading and is prose.
        let document = painted("Some prose.\n\n--\n")
        #expect(marked(document.storage).count == 1,
                "the blank line did not close the paragraph above the dash")
        // Directly under the paragraph it is a setext underline, and inviolable.
        #expect(marked(painted("Some prose.\n--\n").storage).isEmpty)
    }

    /// §5.2's convergence rule compares the carried state, and the container
    /// stack is now part of it: opening a fence inside a blockquote at the top
    /// has to clear the marks below.
    @Test("Toggling a quoted fence at the top clears the marks below it")
    func convergenceCoversContainers() {
        let document = painted("> a -- b\n> c -- d\n> e -- f\n")
        #expect(marked(document.storage).count == 3)

        document.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "> ```\n")
        document.highlighter.edited(document.storage, range: NSRange(location: 0, length: 6),
                                    changeInLength: 6, visible: wide)
        #expect(marked(document.storage).isEmpty,
                "the lines below a newly quoted fence kept their prose marks")
    }
}
