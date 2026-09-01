import Foundation
import Testing
@testable import AppCore

/// A scratch directory that goes away with the test.
@MainActor
final class Scratch {
    let root: URL
    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdviewer-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    var store: AppStore { AppStore(root: root.appendingPathComponent("support")) }

    @discardableResult
    func write(_ name: String, _ text: String) -> URL {
        let url = root.appendingPathComponent(name)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Write-temp-then-rename, the way every editor saves — and the thing
    /// §9.3's watch has to survive.
    func externalSave(_ url: URL, _ text: String) {
        externalSave(url, Data(text.utf8))
    }

    /// Bytes rather than a string, for the files §3.1 is about: a BOM and CRLF
    /// are not something `String.write` will produce.
    func externalSave(_ url: URL, _ data: Data) {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent("ext-\(UUID().uuidString).tmp")
        try? data.write(to: temporary)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: temporary)
    }
}

/// A workspace, a persistence and a settings store, wired the way
/// `AppDelegate` wires them.
///
/// It exists to hold all three: `Persistence.workspace` and
/// `Workspace.persistence` are each `weak`, so a test that binds one of them to
/// `_` keeps nothing alive and every assertion after it silently passes.
@MainActor
final class Wired {
    let workspace = Workspace()
    let persistence: Persistence
    let settings: SettingsStore

    init(
        store: AppStore,
        draftDelay: Duration = DraftJournal.defaultDelay,
        sessionDelay: Duration = SessionStore.defaultDelay
    ) {
        persistence = Persistence(store: store, draftDelay: draftDelay, sessionDelay: sessionDelay)
        settings = SettingsStore(store: store)
        persistence.attach(workspace: workspace, settings: settings)
    }

    var tabs: [TabModel] { workspace.tabs }
}

/// A document long enough to be fingerprintable (§9.2 needs 5 distinct lines).
func sampleDocument(_ title: String, extra: String = "") -> String {
    """
    # \(title)

    The first paragraph of the document, which is distinctive enough.
    A second line that also carries content.
    A third line, different again.
    A fourth line for good measure.
    A fifth line so the fingerprint is matchable.
    \(extra)
    """
}

/// Polls until the condition holds, counting *polls* rather than wall-clock
/// time.
///
/// Every test in this target is `@MainActor`, and the suite runs them in
/// parallel: a long synchronous test elsewhere in the run starves this loop, so
/// a deadline can expire without the condition ever having been looked at.
/// Four external-change tests failed that way in the full run and passed on
/// their own.
@MainActor
func settle(until condition: @MainActor () -> Bool, polls: Int = 400) async {
    for _ in 0..<polls {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("timed out")
}

// MARK: - §9.2 Fingerprinting

@Suite("Fingerprinting (§9.2)")
struct FingerprintTests {
    @Test("Trimming and de-duplication decide what a document is made of")
    func computation() {
        let print = Fingerprint.compute("  # Title  \n\n\n# Title\nbody\n")
        // The repeated line collapses; the blank lines contribute nothing.
        #expect(print.hashes.count == 2)
        // Leading and trailing space is not part of a line's identity, so
        // re-indenting a file still matches it.
        #expect(Fingerprint.compute("# Title\nbody") == print)
    }

    @Test("At most 400 distinct lines are hashed, and repeats do not use up the cap")
    func capped() {
        let text = (1...900).map { "line \($0)" }.joined(separator: "\n")
        #expect(Fingerprint.compute(text).hashes.count == Fingerprint.limit)

        // De-duplication before the cap, which is where the shipped code
        // diverges from §9.2's literal pipeline order. Taking the first 400
        // lines and *then* de-duplicating yields one hash here, which fails
        // `isMatchable` and leaves the document permanently unmatchable.
        let repetitive = Array(repeating: "| Region | 12 | 4.5 |", count: 400)
            + (1...10).map { "line \($0)" }
        let print = Fingerprint.compute(repetitive.joined(separator: "\n"))
        #expect(print.hashes.count == 11)
        #expect(print.isMatchable)
    }

    /// The reason §9.2 uses containment rather than Jaccard: appending to a
    /// document must not lose its settings.
    @Test("Appending a large section still matches; Jaccard would not")
    func containmentSurvivesGrowth() {
        let original = Fingerprint.compute(sampleDocument("Report"))
        let grown = Fingerprint.compute(
            sampleDocument("Report", extra: (1...200).map { "new line \($0)" }.joined(separator: "\n"))
        )
        #expect(original.containment(in: grown) == 1.0)
        #expect(original.matches(grown))

        // The Jaccard the spec rejects, computed here to show it would fail.
        let a = Set(original.hashes), b = Set(grown.hashes)
        let jaccard = Double(a.intersection(b).count) / Double(a.union(b).count)
        #expect(jaccard < Fingerprint.threshold)
    }

    @Test("A document sharing no lines does not match")
    func divergence() {
        let original = Fingerprint.compute(sampleDocument("Report"))
        let other = Fingerprint.compute("""
        # Shopping

        Milk and bread from the corner shop.
        Something for dinner on Thursday.
        A birthday card for next week.
        Batteries, the small round ones.
        """)
        #expect(!original.matches(other))
    }

    /// The threshold is a real boundary, not a formality: two documents sharing
    /// most of their lines *should* match, which is what makes an edited file
    /// keep its settings.
    @Test("The threshold sits where §9.2 puts it")
    func thresholdBoundary() {
        let stored = Fingerprint.compute((1...10).map { "line \($0)" }.joined(separator: "\n"))
        // Eight of the ten stored lines survive: 0.8, exactly at the threshold.
        let mostlyIntact = Fingerprint.compute(
            ((1...8).map { "line \($0)" } + ["something new", "and another"]).joined(separator: "\n"))
        #expect(stored.containment(in: mostlyIntact) == 0.8)
        #expect(stored.matches(mostlyIntact))

        // Seven survive: 0.7, below it.
        let mostlyGone = Fingerprint.compute(
            ((1...7).map { "line \($0)" } + ["new a", "new b", "new c"]).joined(separator: "\n"))
        #expect(stored.containment(in: mostlyGone) == 0.7)
        #expect(!stored.matches(mostlyGone))
    }

    /// §9.2: too little signal, and a false positive across two stubs would be
    /// worse than a miss.
    @Test("A file with fewer than five distinct lines is not matchable")
    func tooShort() {
        let stub = Fingerprint.compute("# Title\n\nOne line.")
        #expect(!stub.isMatchable)
        #expect(!stub.matches(stub))
    }
}

// MARK: - §9.2 Resolution, the copy-versus-rename test

@MainActor
@Suite("Resolving an opened file to its record (§9.2)")
struct ResolutionTests {
    /// The first of M6's acceptance criteria.
    @Test("A renamed and edited file reopens with its own settings")
    func renamedAndEdited() throws {
        let scratch = Scratch()
        let original = scratch.write("report.md", sampleDocument("Report"))
        let records = DocumentRecords(store: scratch.store)
        records.claim(url: original, text: sampleDocument("Report"),
                       overrides: ["body.size": .number(21)])

        // Renamed *and* edited: neither path nor content is what was stored.
        try FileManager.default.removeItem(at: original)
        let edited = sampleDocument("Report", extra: "An added paragraph, written elsewhere.")
        let renamed = scratch.write("report-final.md", edited)

        let resolved = records.adopt(url: renamed, text: edited)
        #expect(resolved?.overrides["body.size"] == .number(21))
        #expect(resolved?.path == renamed.path)
        // Reassigned, not cloned: there is still exactly one record.
        #expect(records.records.count == 1)
    }

    /// The second. A copy matches the fingerprint just as strongly as a rename,
    /// so the stored path is what tells them apart.
    @Test("A copied file does not steal the original's settings")
    func copyDoesNotSteal() {
        let scratch = Scratch()
        let text = sampleDocument("Template")
        let original = scratch.write("template.md", text)
        let records = DocumentRecords(store: scratch.store)
        let record = records.claim(url: original, text: text,
                                    overrides: ["body.size": .number(21)])

        // The original is still there — this is a duplicate, not a rename.
        let copy = scratch.write("template-copy.md", text)
        let resolved = records.adopt(url: copy, text: text)

        #expect(resolved?.id != record.id, "the copy took the original's record")
        #expect(resolved?.path == copy.path)
        // Cloned settings are a convenience; the original keeping its own is
        // the requirement.
        #expect(records.record(id: record.id)?.path == original.path)
        #expect(records.records.count == 2)

        // And reopening the original must not steal them back.
        let reopened = records.adopt(url: original, text: text)
        #expect(reopened?.id == record.id)
    }

    @Test("An externally edited original still counts as present, so the opened file is a copy")
    func editedOriginalIsStillACopy() {
        let scratch = Scratch()
        let text = sampleDocument("Notes")
        let original = scratch.write("notes.md", text)
        let records = DocumentRecords(store: scratch.store)
        let record = records.claim(url: original, text: text, overrides: ["body.size": .number(19)])

        // The original changed on disk since the record was written, which §9.3
        // permits without a save. Cloning is the conservative branch: it never
        // strips settings from a file that is still there.
        scratch.write("notes.md", sampleDocument("Notes", extra: "Edited in another editor."))
        let copy = scratch.write("notes-2.md", text)

        let resolved = records.adopt(url: copy, text: text)
        #expect(resolved?.id != record.id)
        #expect(records.record(id: record.id)?.path == original.path)
    }

    @Test("An exact path match wins without consulting the fingerprint")
    func pathFirst() {
        let scratch = Scratch()
        let url = scratch.write("a.md", sampleDocument("A"))
        let records = DocumentRecords(store: scratch.store)
        let record = records.claim(url: url, text: sampleDocument("A"),
                                    overrides: ["body.size": .number(18)])
        // Contents replaced wholesale: the fingerprint cannot match any more.
        let rewritten = "# Utterly different\n\nnothing\nin\ncommon\nat all\nhere\n"
        #expect(records.adopt(url: url, text: rewritten)?.id == record.id)
    }

    @Test("A file with no match gets no record until it overrides something")
    func noMatch() {
        let scratch = Scratch()
        let records = DocumentRecords(store: scratch.store)
        #expect(records.adopt(url: scratch.write("x.md", sampleDocument("X")),
                              text: sampleDocument("X")) == nil)
        #expect(records.records.isEmpty)
    }

    @Test("Records survive a reopened store")
    func recordsSurviveTheStore() {
        let scratch = Scratch()
        let store = scratch.store
        let url = scratch.write("keep.md", sampleDocument("Keep"))
        DocumentRecords(store: store)
            .claim(url: url, text: sampleDocument("Keep"), overrides: ["body.size": .number(20)])
        #expect(DocumentRecords(store: store).record(forPath: url)?.overrides["body.size"]
                == .number(20))
    }

    /// §9.2 prunes "preferring to drop records whose path no longer exists and
    /// which hold no overrides". The record that has to survive is deliberately
    /// the *least* recently opened one: with it the most recent, plain LRU keeps
    /// it too, and deleting the whole preference left every test green.
    @Test("Pruning drops the empty and missing records before the oldest useful one")
    func pruningPrefersEmptyAndMissing() {
        let scratch = Scratch()
        let records = DocumentRecords(store: scratch.store)
        let url = scratch.write("keep.md", sampleDocument("Keep"))
        records.upsert(DocumentRecord(
            path: url.path,
            fingerprint: Fingerprint.compute(sampleDocument("Keep")),
            lineCount: 8,
            lastOpened: Date(timeIntervalSince1970: 0),
            overrides: ["body.size": .number(20)]
        ))
        // Newer than it, and worth nothing: no overrides, and no file there.
        for i in 0..<(DocumentRecords.capacity + 20) {
            records.upsert(DocumentRecord(
                path: "/nowhere/\(i).md",
                fingerprint: Fingerprint(hashes: []),
                lineCount: 0,
                lastOpened: Date(timeIntervalSince1970: 1_000_000 + Double(i))
            ))
        }
        #expect(records.records.count <= DocumentRecords.capacity)
        #expect(records.record(forPath: url)?.overrides["body.size"] == .number(20),
                "the only record holding overrides was pruned before empty, missing ones")
    }

    /// §9.6 lets Save As land on a file that already has a record. The record
    /// follows the tab, so the one it displaces has to go: two records claiming
    /// one path left `record(forPath:)` answering with whichever came first —
    /// the settings of the document that had just been overwritten.
    @Test("One canonical path holds one record")
    func onePathOneRecord() {
        let scratch = Scratch()
        let target = scratch.write("target.md", sampleDocument("Target"))
        let records = DocumentRecords(store: scratch.store)

        let displaced = records.claim(url: target, text: sampleDocument("Target"),
                                      overrides: ["body.size": .number(11)])
        // A different document, saved over the same path.
        let saved = records.claim(url: target, text: sampleDocument("Other"),
                                  overrides: ["body.size": .number(29)])
        #expect(records.records.filter { $0.url.canonicalKey == target.canonicalKey }.count == 1,
                "two records now claim one path")
        #expect(records.record(forPath: target)?.overrides["body.size"] == .number(29))
        #expect(saved.id == displaced.id, "the record at the path was reused, not duplicated")

        // And a Save As that carries its own record onto the path displaces the
        // one already there rather than joining it.
        let other = scratch.write("other.md", sampleDocument("Elsewhere"))
        let moving = records.claim(url: other, text: sampleDocument("Elsewhere"),
                                   overrides: ["body.size": .number(13)])
        records.claim(url: target, text: sampleDocument("Elsewhere"),
                      overrides: ["body.size": .number(13)], preferring: moving.id)
        #expect(records.records.filter { $0.url.canonicalKey == target.canonicalKey }.count == 1)
        #expect(records.record(forPath: target)?.id == moving.id)
        #expect(records.record(id: saved.id) == nil, "the displaced record was left behind")
    }
}

// MARK: - §9.3 External changes

@MainActor
@Suite("External changes (§9.3)")
struct ExternalChangeTests {
    /// The third acceptance criterion, and the trap §9.3 is written around: an
    /// atomic save unlinks the watched inode, so a naive watcher reports the
    /// ordinary external edit as a deletion and then goes deaf.
    @Test("An external atomic save reloads rather than detaching")
    func atomicSaveIsNotADeletion() async {
        let scratch = Scratch()
        let url = scratch.write("watched.md", "original\n")
        let events = Events()
        let watcher = FileWatcher(url: url, settle: .milliseconds(60)) { event in
            Task { @MainActor in events.record(event) }
        }
        defer { watcher.stop() }

        try? await Task.sleep(for: .milliseconds(150))
        scratch.externalSave(url, "changed by another editor\n")

        await settle { events.modified > 0 || events.detached > 0 }
        #expect(events.modified > 0)
        #expect(events.detached == 0, "an atomic save was reported as a deletion")
    }

    @Test("A second external save is still seen — the watch was re-armed")
    func watchSurvivesTheSave() async {
        let scratch = Scratch()
        let url = scratch.write("watched.md", "original\n")
        let events = Events()
        let watcher = FileWatcher(url: url, settle: .milliseconds(60)) { event in
            Task { @MainActor in events.record(event) }
        }
        defer { watcher.stop() }

        try? await Task.sleep(for: .milliseconds(150))
        scratch.externalSave(url, "first\n")
        await settle { events.modified >= 1 }
        scratch.externalSave(url, "second\n")
        await settle { events.modified >= 2 }
        #expect(events.modified >= 2)
    }

    @Test("A genuine deletion detaches")
    func deletionDetaches() async {
        let scratch = Scratch()
        let url = scratch.write("doomed.md", "text\n")
        let events = Events()
        let watcher = FileWatcher(url: url, settle: .milliseconds(60)) { event in
            Task { @MainActor in events.record(event) }
        }
        defer { watcher.stop() }

        try? await Task.sleep(for: .milliseconds(150))
        try? FileManager.default.removeItem(at: url)
        await settle { events.detached > 0 }
        #expect(events.detached > 0)
    }

    @MainActor
    final class Events {
        private(set) var modified = 0
        private(set) var detached = 0
        func record(_ event: FileWatcher.Event) {
            switch event {
            case .modified: modified += 1
            case .detached: detached += 1
            }
        }
    }

    /// §9.3: "the app's own writes are suppressed by recording the inode and
    /// mtime it just wrote and ignoring the next event that matches". Nothing
    /// touched `noteOwnWrite`, `FileStamp` or `suppress` before this: making
    /// `noteOwnWrite` record nothing left the whole suite green.
    @Test("A write this app stamped is not reported back, and the next one still is")
    func ownWriteIsSuppressed() async {
        let scratch = Scratch()
        let url = scratch.write("mine.md", "original\n")
        let events = Events()
        let watcher = FileWatcher(url: url, settle: .milliseconds(200)) { event in
            Task { @MainActor in events.record(event) }
        }
        defer { watcher.stop() }
        try? await Task.sleep(for: .milliseconds(150))

        // The shape of MDViewer's own save: atomic, so the watched inode is
        // unlinked and the watch has to move — while staying quiet about it.
        scratch.externalSave(url, "written by this app\n")
        watcher.noteOwnWrite()
        try? await Task.sleep(for: .milliseconds(500))
        #expect(events.modified == 0, "the app's own save was reported as an external change")
        #expect(events.detached == 0)

        // Suppression is not permanent: the next editor to touch the file is
        // still heard. (More than one event can arrive for one save — the
        // re-armed descriptor sees the replacement, and the delete on the old
        // inode is answered a settle later — so this counts saves heard, not
        // events.)
        scratch.externalSave(url, "and now somebody else\n")
        await settle { events.modified > 0 }
        #expect(events.detached == 0)
    }
}

// MARK: - §9.3 External changes, at the document rather than the watcher

/// The third acceptance criterion is about a *document*, and `FileWatcher` has
/// no idea one exists. Gutting `Persistence.fileChanged` and `Persistence.reload`
/// left all 302 tests green, because nothing above the watcher was asserted.
@MainActor
@Suite("An open document and the file underneath it (§9.3)")
struct DocumentExternalChangeTests {
    @Test("A clean buffer reloads silently and keeps its place")
    func cleanBufferReloads() async {
        let scratch = Scratch()
        let url = scratch.write("watched.md", "alpha\nbravo\ncharlie\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.syncLine = 3

        scratch.externalSave(url, "alpha\nbravo\ndelta\n")
        await settle { tab.document.text.contains("delta") }

        #expect(tab.document.isDirty == false, "a silent reload left the buffer dirty")
        #expect(tab.externalChange == nil, "a clean buffer must not raise the banner")
        #expect(tab.syncLine == 3, "the scroll position was lost")
        #expect(tab.isDetached == false)
    }

    @Test("A dirty buffer raises the banner and keeps every character")
    func dirtyBufferAsks() async {
        let scratch = Scratch()
        let url = scratch.write("watched.md", "on disk\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.document.replaceText("what I am typing\n", markingDirty: true)

        scratch.externalSave(url, "what somebody else typed\n")
        await settle { tab.externalChange != nil }

        #expect(tab.document.text == "what I am typing\n", "the buffer was reloaded over")
        #expect(tab.document.isDirty)

        // §9.3's "Reload and discard mine" is the reader's choice, not the
        // app's, and it is the same reload the clean path takes.
        wired.persistence.reload(tab)
        #expect(tab.document.text == "what somebody else typed\n")
        #expect(tab.externalChange == nil)
        #expect(tab.document.isDirty == false)
    }

    /// The seam between §9.3's reload and §6.4's undo stack, and the worst
    /// defect the whole-app review found.
    ///
    /// Verified in the running app on HEAD 2d34b11: one typography fix, ⌘S,
    /// an external rewrite, the silent reload §9.3 promises — then one ⌘Z, and
    /// `BRAND NEW CONTENT FROM ANOTHER EDITOR` became
    /// `BRAND NEW CONTENT F"OM ANOTHER EDITOR`. The inverse edit landed at its
    /// old offset in text it had never touched, `Document.perform` bounds-checks
    /// but cannot content-check, and the tab was left dirty — so the next ⌘S
    /// wrote the corruption over a file somebody else had just written.
    @Test("Undo after a silent reload cannot replay an edit into the new text")
    func undoAfterReloadCannotCorrupt() async {
        let scratch = Scratch()
        let url = scratch.write("typo.md", "He said \"hello\" and then left.\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!

        // The edit must be shown to have *landed*: the first attempt at this
        // test passed against the broken code because the action under it made
        // no edit and registered no undo, so there was nothing to replay.
        TypographyActions.fixTypography(tab, settings: wired.settings, in: wired.workspace)
        let fixed = "He said \u{201C}hello\u{201D} and then left.\n"
        #expect(tab.document.text == fixed, "the edit never happened")
        #expect(tab.document.undoManager.canUndo, "no undo entry was registered")
        #expect(wired.workspace.save(tab))

        let replacement = "BRAND NEW CONTENT FROM ANOTHER EDITOR line 00\n"
        scratch.externalSave(url, replacement)
        await settle { tab.document.text == replacement }
        #expect(tab.document.isDirty == false, "the silent reload left the buffer dirty")

        tab.document.undoManager.undo()

        // §2.4: "a reload costs one undo step". One step back is the whole
        // previous buffer — never the new text with an old edit replayed into
        // it, which is what every character of `replacement` surviving asserts.
        #expect(tab.document.text == fixed,
                "one undo produced \(tab.document.text.debugDescription)")
        #expect(tab.document.isDirty,
                "the buffer no longer matches the file, so the dot must light (§9.3)")
        #expect(tab.document.undoManager.canUndo == false,
                "an entry addressing the discarded buffer survived it")

        tab.document.undoManager.redo()
        #expect(tab.document.text == replacement, "redo did not restore the reloaded file")
        #expect(tab.document.isDirty == false)
    }

    /// `.attrib` fires for a `touch` or a `chmod`, and one `replaceItemAt` can
    /// deliver several events — none of which means the bytes changed. Since
    /// §2.4 now takes the undo stack with the buffer, an unnecessary reload
    /// would quietly cost the reader every step of their history.
    @Test("An event that does not change the file leaves the buffer and its history alone")
    func aRedundantReloadChangesNothing() {
        let scratch = Scratch()
        let url = scratch.write("steady.md", "He said \"hello\" and then left.\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        TypographyActions.fixTypography(tab, settings: wired.settings, in: wired.workspace)
        #expect(wired.workspace.save(tab))
        let fixed = tab.document.text
        let revision = tab.document.revision

        wired.persistence.reload(tab)           // what a `touch` produces

        #expect(tab.document.text == fixed)
        #expect(tab.document.revision == revision, "the buffer was replaced for nothing")
        #expect(tab.document.undoManager.canUndo, "the undo history was thrown away")
        tab.document.undoManager.undo()
        #expect(tab.document.text == "He said \"hello\" and then left.\n",
                "undo no longer reaches the reader's own edit")
    }

    /// §9.3 has exactly two states for a filesystem with many. A failed read
    /// meant "gone": `chmod 000` produced the struck-through tab and "The file
    /// for this document is no longer there" about a file sitting in plain
    /// view — and while that banner is up ⌘S is diverted to Save As, steering
    /// the reader into writing a duplicate, when an atomic write over a
    /// mode-000 file succeeds.
    @Test("A file that cannot be read is not a file that is gone")
    func anUnreadableFileIsNotDetached() throws {
        let scratch = Scratch()
        let url = scratch.write("locked.md", "still right there\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                       ofItemAtPath: url.path) }
        wired.persistence.reload(tab)               // what the `.attrib` event does

        #expect(tab.isDetached == false, "the app said a file that is there is gone")
        #expect(tab.isUnreadable, "nothing told the reader why the file did not load")
        #expect(tab.document.text == "still right there\n")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        wired.persistence.reload(tab)
        #expect(tab.isUnreadable == false, "the tab never recovered")
    }

    /// §9.2's fingerprint exists so per-document settings survive a rename.
    /// A record *created* by a first override took its fingerprint from the
    /// live buffer — and tweaking the rendering while drafting is exactly when
    /// that buffer is unsaved, so the fingerprint described text that had never
    /// been on disk and the rename survival it was for was quietly disarmed.
    @Test("An override made over unsaved text fingerprints the file, not the buffer")
    func overrideFingerprintsWhatIsOnDisk() {
        let scratch = Scratch()
        let onDisk = sampleDocument("On disk")
        let url = scratch.write("draft.md", onDisk)
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.document.replaceText(sampleDocument("Completely different, unsaved"),
                                 markingDirty: true)

        wired.settings.set("body.size", .number(11), scope: .document, for: tab)

        let record = tab.recordID.flatMap { wired.persistence.records.record(id: $0) }
        #expect(record != nil, "§9.2 step 3: a first override creates a record")
        #expect(record?.fingerprint == Fingerprint.compute(onDisk),
                "the record was fingerprinted against text that was never on disk")
    }

    /// §6.4's sheet is showing before/after previews read out of the live
    /// document, so a reload under it makes every one of them fiction — and the
    /// reader goes on answering questions about text that is no longer there.
    @Test("A reload takes down an open confirm walk")
    func reloadDismissesTheConfirmWalk() async {
        let scratch = Scratch()
        let url = scratch.write("walk.md", "He said \"hello\" -- and then left.\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        wired.settings.set("typography.confirmEach", .choice("confirm"), scope: .global, for: nil)

        TypographyActions.fixTypography(tab, settings: wired.settings, in: wired.workspace)
        #expect(wired.workspace.typographySession != nil, "the walk never opened")

        scratch.externalSave(url, "Some entirely unrelated prose.\n")
        await settle { tab.document.text.contains("unrelated") }

        #expect(wired.workspace.typographySession == nil,
                "the sheet stayed up over a document it no longer describes")
    }

    /// The same root cause seen from the banner: `Reload and Discard Mine` sits
    /// inches from `Keep Mine`, appears while the reader is typing, and was the
    /// only single unconfirmed gesture in the app that destroyed unsaved text.
    @Test("Reload and Discard Mine is recoverable in one undo step")
    func discardingMineIsUndoable() async {
        let scratch = Scratch()
        let url = scratch.write("watched.md", "on disk\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.document.replaceText("an afternoon of unsaved work\n", markingDirty: true)

        scratch.externalSave(url, "what somebody else typed\n")
        await settle { tab.externalChange != nil }
        wired.persistence.reload(tab)                       // the banner's button
        #expect(tab.document.text == "what somebody else typed\n")

        tab.document.undoManager.undo()
        #expect(tab.document.text == "an afternoon of unsaved work\n",
                "the discarded buffer was unrecoverable")
        #expect(tab.document.isDirty, "the recovered text differs from the file")
    }

    @Test("A deleted file detaches the tab without touching the buffer")
    func deletionDetachesTheTab() async {
        let scratch = Scratch()
        let url = scratch.write("doomed.md", "still here\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.document.replaceText("unsaved work\n", markingDirty: true)

        try? FileManager.default.removeItem(at: url)
        await settle { tab.isDetached }
        #expect(tab.document.text == "unsaved work\n")
        #expect(tab.document.isDirty)
    }

    /// §3.1's recorded shape has to survive the reload, or the next ⌘S rewrites
    /// every line of a file another editor converted to CRLF.
    @Test("A reload carries the file's new BOM and line endings forward")
    func reloadCarriesTheFileShapeForward() async throws {
        let scratch = Scratch()
        let url = scratch.write("shape.md", "alpha\nbravo\ncharlie\n")     // LF, no BOM
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!

        // Another editor rewrites it as UTF-8-with-BOM, CRLF throughout.
        var rewritten = Data([0xEF, 0xBB, 0xBF])
        rewritten.append(Data("alpha\r\nbravo\r\ndelta\r\n".utf8))
        scratch.externalSave(url, rewritten)
        await settle { tab.document.text.contains("delta") }

        #expect(wired.workspace.save(tab))
        let saved = try Data(contentsOf: url)
        #expect(saved.prefix(3) == Data([0xEF, 0xBB, 0xBF]), "the BOM was dropped on save")
        #expect(String(decoding: saved, as: UTF8.self).contains("\r\n"),
                "every line of a CRLF file was rewritten as LF")
    }

    /// The watch has to survive the app's own save — it is a write-temp-then-
    /// rename like any other, and the inode it was bound to is gone afterwards.
    @Test("An external change after our own save is still seen")
    func theWatchSurvivesOurOwnSave() async {
        let scratch = Scratch()
        let url = scratch.write("watched.md", "before\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.document.replaceText("saved by me\n", markingDirty: true)
        #expect(wired.workspace.save(tab))

        try? await Task.sleep(for: .milliseconds(300))
        #expect(tab.externalChange == nil, "our own save came back as an external change")
        #expect(tab.document.text == "saved by me\n")

        scratch.externalSave(url, "and then somebody else\n")
        await settle { tab.document.text.contains("somebody else") }
    }
}

// MARK: - §9.3 Session and drafts

@MainActor
@Suite("Session and crash recovery (§9.3, §9.6)")
struct SessionTests {
    /// The fourth acceptance criterion, on the path that actually carries it.
    /// `flushOnQuit` is reached only from `applicationWillTerminate` and
    /// `applicationShouldTerminate`, so a test that calls it is testing the
    /// *clean* quit; what survives a kill is whatever §9.3's debounce has
    /// already written on its own.
    @Test("A force-quit loses nothing")
    func forceQuitKeepsUnsavedWork() async {
        let scratch = Scratch()
        let url = scratch.write("draft.md", "on disk\n")
        let wired = Wired(store: scratch.store, draftDelay: .milliseconds(120))
        let tab = wired.workspace.open(url)!

        tab.document.replaceText("edited but never saved\n", markingDirty: true)
        wired.persistence.documentChanged(tab)          // what typing does (§9.3)
        #expect(wired.persistence.drafts.all().isEmpty,
                "the journal wrote before the debounce, on every keystroke")
        await settle { !wired.persistence.drafts.all().isEmpty }

        // Nothing else runs: no flush, no clean quit, the process simply ends.
        let second = Wired(store: scratch.store)
        second.persistence.restore(into: second.workspace)

        #expect(second.tabs.count == 1)
        #expect(second.tabs.first?.document.text == "edited but never saved\n")
        #expect(second.tabs.first?.document.isDirty == true,
                "restored work must be dirty, or ⌘W will discard it silently")
        // The file itself was not touched.
        #expect((try? String(contentsOf: url, encoding: .utf8)) == "on disk\n")
    }

    /// §9.3's crash-safe restore, and the half of the deep-nesting crash that
    /// the depth cap does not cover: *any* crash in the render path takes the
    /// app down mid-render, and restore then reopens the tab that did it.
    /// Verified end to end on HEAD 2d34b11 — the app died, and two relaunches
    /// died the same way, with another tab's unsaved draft correct on disk and
    /// unreachable behind the loop.
    @Test("A document that was being rendered when the app died comes back unrendered")
    func aRenderThatNeverReturnedSuspendsThatTabOnly() async {
        let scratch = Scratch()
        let poison = scratch.write("poison.md", "# Whatever killed the renderer\n")
        let ordinary = scratch.write("ordinary.md", "# Perfectly fine\n")

        // The run that died: two tabs, one of them mid-render when it ended.
        let first = Wired(store: scratch.store)
        let doomed = first.workspace.open(poison)!
        first.workspace.open(ordinary)
        doomed.renderBreadcrumb?(true)                  // entering the pipeline
        first.persistence.flushOnQuit()                 // …and the process ends there

        let second = Wired(store: scratch.store)
        second.persistence.restore(into: second.workspace)

        let restored = second.tabs.first { $0.document.url?.lastPathComponent == "poison.md" }
        let other = second.tabs.first { $0.document.url?.lastPathComponent == "ordinary.md" }
        #expect(restored?.renderSuspended == true, "the app would die on this tab again")
        #expect(restored?.document.text == "# Whatever killed the renderer\n",
                "the text is what the reader came back for")
        #expect(other?.renderSuspended == false, "an innocent tab lost its preview")

        restored?.scheduleRender(debounce: .zero)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(restored?.rendered == nil, "the render it died on was attempted anyway")

        // And the breadcrumb is not sticky: it describes the last run only.
        #expect(second.persistence.breadcrumb.suspects().isEmpty)
        let third = Wired(store: scratch.store)
        third.persistence.restore(into: third.workspace)
        #expect(third.tabs.allSatisfy { !$0.renderSuspended },
                "a tab suspended once stays suspended for ever")
    }

    /// The breadcrumb is only worth anything if a render that *returns* takes
    /// it away again — otherwise the first document ever opened is suspended
    /// at every launch afterwards.
    @Test("A render that comes back leaves no breadcrumb")
    func aCompletedRenderClearsTheBreadcrumb() async {
        let scratch = Scratch()
        let url = scratch.write("fine.md", "# Renders fine\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!

        tab.scheduleRender(debounce: .zero)
        await settle { tab.rendered != nil }
        #expect(wired.persistence.breadcrumb.suspects().isEmpty,
                "a completed render left \(wired.persistence.breadcrumb.suspects())")
        #expect(!FileManager.default.fileExists(atPath: scratch.store.renderingFile.path))
    }

    /// The clean quit: ⌘Q an instant after a keystroke, with the debounce still
    /// pending. `flushOnQuit` is what stops that last edit being the one lost.
    @Test("A clean quit writes the edit the debounce had not reached yet")
    func cleanQuitFlushesTheLastEdit() {
        let scratch = Scratch()
        let url = scratch.write("draft.md", "on disk\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.document.replaceText("typed a moment before ⌘Q\n", markingDirty: true)
        wired.persistence.documentChanged(tab)

        wired.persistence.flushOnQuit()

        let second = Wired(store: scratch.store)
        second.persistence.restore(into: second.workspace)
        #expect(second.tabs.first?.document.text == "typed a moment before ⌘Q\n")
        #expect(second.tabs.first?.document.isDirty == true)
    }

    /// §9.3's debounce, which nothing executed: `fatalError` in either
    /// `Persistence.documentChanged` or `DraftJournal.schedule` left all 302
    /// tests passing, since their only call site is a SwiftUI `onChange`.
    @Test("Typing journals once, after the pause — not per keystroke")
    func draftDebounce() async {
        let scratch = Scratch()
        let url = scratch.write("typing.md", "on disk\n")
        let wired = Wired(store: scratch.store, draftDelay: .milliseconds(200))
        let tab = wired.workspace.open(url)!

        tab.document.replaceText("first\n", markingDirty: true)
        wired.persistence.documentChanged(tab)
        tab.document.replaceText("second\n", markingDirty: true)
        wired.persistence.documentChanged(tab)
        #expect(wired.persistence.drafts.all().isEmpty)

        await settle { !wired.persistence.drafts.all().isEmpty }
        try? await Task.sleep(for: .milliseconds(250))
        let drafts = wired.persistence.drafts.all()
        #expect(drafts.count == 1, "a second keystroke queued a second draft")
        #expect(drafts.first?.text == "second\n")
    }

    /// The window the debounce opens: a save inside it must leave nothing
    /// behind, or the next launch offers to restore a copy of a file that is
    /// already correct on disk.
    @Test("A save inside the debounce window leaves no draft")
    func savingInsideTheWindowLeavesNothing() async {
        let scratch = Scratch()
        let url = scratch.write("typing.md", "on disk\n")
        let wired = Wired(store: scratch.store, draftDelay: .milliseconds(150))
        let tab = wired.workspace.open(url)!

        tab.document.replaceText("typed then saved\n", markingDirty: true)
        wired.persistence.documentChanged(tab)
        #expect(wired.workspace.save(tab))

        try? await Task.sleep(for: .milliseconds(400))
        #expect(wired.persistence.drafts.all().isEmpty,
                "the debounced write landed after the save that discarded it")
    }

    /// The write and the cancellation have to be one critical section: with the
    /// `isCancelled` check outside the lock, a `discard` from a save landing
    /// between them left a draft behind a clean save in 93 to 162 of 200 trials
    /// at matched timing — and with no debounce at all, every time.
    @Test("A discard beats a write already scheduled, however short the debounce")
    func discardBeatsAScheduledWrite() async {
        let scratch = Scratch()
        let journal = DraftJournal(store: scratch.store, delay: .zero)
        let id = UUID()
        journal.schedule(Draft(tabID: id, path: "/tmp/gone.md", text: "typed then saved\n"))
        journal.discard(tabID: id)

        try? await Task.sleep(for: .milliseconds(200))
        #expect(journal.all().isEmpty, "a draft was left behind a clean save")
    }

    /// What `flushOnQuit` ends with drops the queued writes rather than
    /// performing them: it has just written each dirty tab's *current* text, and
    /// what is queued is an older snapshot of the same buffer, so letting it
    /// land would undo the flush rather than complete it.
    @Test("A queued draft cannot land after the flush that superseded it")
    func queuedDraftCannotOverwriteTheFlush() async {
        let scratch = Scratch()
        let url = scratch.write("typing.md", "on disk\n")
        let wired = Wired(store: scratch.store, draftDelay: .milliseconds(100))
        let tab = wired.workspace.open(url)!

        tab.document.replaceText("first\n", markingDirty: true)
        wired.persistence.documentChanged(tab)
        tab.document.replaceText("second, a moment before ⌘Q\n", markingDirty: true)
        wired.persistence.flushOnQuit()

        try? await Task.sleep(for: .milliseconds(300))
        #expect(wired.persistence.drafts.all().map(\.text) == ["second, a moment before ⌘Q\n"])
    }

    /// An undo back to what the file holds clears the dot (§9.3), and with it
    /// the reason the draft existed.
    @Test("Undoing back to the file's text drops the draft")
    func undoingToCleanDropsTheDraft() async {
        let scratch = Scratch()
        let url = scratch.write("typing.md", "on disk\n")
        let wired = Wired(store: scratch.store, draftDelay: .milliseconds(100))
        let tab = wired.workspace.open(url)!

        tab.document.replaceText("typed\n", markingDirty: true)
        wired.persistence.documentChanged(tab)
        await settle { !wired.persistence.drafts.all().isEmpty }

        tab.document.replaceText("on disk\n")          // clean again
        wired.persistence.documentChanged(tab)
        #expect(wired.persistence.drafts.all().isEmpty)
    }

    @Test("A clean save drops the draft")
    func savingDiscardsTheDraft() {
        let scratch = Scratch()
        let url = scratch.write("saved.md", "before\n")
        let workspace = Workspace()
        let persistence = Persistence(store: scratch.store)
        persistence.attach(workspace: workspace, settings: SettingsStore())
        let tab = workspace.open(url)!

        tab.document.replaceText("after\n", markingDirty: true)
        persistence.flushOnQuit()
        #expect(!persistence.drafts.all().isEmpty)

        workspace.save(tab)
        #expect(persistence.drafts.all().isEmpty,
                "a saved document would be offered for recovery on next launch")
    }

    /// §9.6: merged by path *before any tab is created*, or one file becomes
    /// two tabs that each journal drafts and each save over the other.
    @Test("A draft and a session entry for one file restore as one tab")
    func draftAndSessionMergeByPath() {
        let scratch = Scratch()
        let url = scratch.write("one.md", "disk\n")
        let store = scratch.store

        SessionStore(store: store).saveNow(SessionState(
            tabs: [SessionTab(id: UUID(), path: url.path, syncLine: 4, selectedLocation: 0)],
            activeTabID: nil
        ))
        // A draft written under a *different* tab id, as a crash mid-session
        // would leave behind.
        DraftJournal(store: store).writeNow(
            Draft(tabID: UUID(), path: url.path, text: "unsaved\n")
        )

        let workspace = Workspace()
        let persistence = Persistence(store: store)
        persistence.attach(workspace: workspace, settings: SettingsStore())
        persistence.restore(into: workspace)

        #expect(workspace.tabs.count == 1)
        #expect(workspace.tabs.first?.document.text == "unsaved\n")
    }

    @Test("Tab order, selection and scroll position come back")
    func orderAndPositions() {
        let scratch = Scratch()
        let first = scratch.write("a.md", "alpha\nbravo\ncharlie\n")
        let second = scratch.write("b.md", "delta\n")
        let store = scratch.store

        let workspace = Workspace()
        let persistence = Persistence(store: store)
        persistence.attach(workspace: workspace, settings: SettingsStore())
        workspace.open(first)
        let secondTab = workspace.open(second)!
        secondTab.syncLine = 3
        workspace.activeTabID = secondTab.id
        persistence.session.saveNow(persistence.currentSession())

        let restored = Workspace()
        let again = Persistence(store: store)
        again.attach(workspace: restored, settings: SettingsStore())
        again.restore(into: restored)

        #expect(restored.tabs.map { $0.document.url?.lastPathComponent } == ["a.md", "b.md"])
        #expect(restored.activeTabID == secondTab.id)
        #expect(restored.tabs.last?.syncLine == 3)
    }

    @Test("An untitled document's draft is keyed by its tab, and comes back")
    func untitledDraft() {
        let scratch = Scratch()
        let store = scratch.store
        let workspace = Workspace()
        let persistence = Persistence(store: store)
        persistence.attach(workspace: workspace, settings: SettingsStore())
        let tab = workspace.newDocument()
        tab.document.replaceText("never saved anywhere\n", markingDirty: true)
        persistence.flushOnQuit()

        let restored = Workspace()
        let again = Persistence(store: store)
        again.attach(workspace: restored, settings: SettingsStore())
        again.restore(into: restored)

        #expect(restored.tabs.count == 1)
        #expect(restored.tabs.first?.document.isUntitled == true)
        #expect(restored.tabs.first?.document.text == "never saved anywhere\n")
    }

    /// The state §9.3 invented *detached* for, across a quit. Making the tab
    /// conditional on the file being readable lost the buffer entirely — no
    /// tab, no banner, no alert — while `DocumentBanner` had spent the session
    /// saying "Your text is safe".
    @Test("A draft whose file was deleted still comes back, detached")
    func detachedDraftRestores() {
        let scratch = Scratch()
        let url = scratch.write("doomed.md", "on disk\n")
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!
        tab.document.replaceText("an afternoon of unsaved work\n", markingDirty: true)
        try? FileManager.default.removeItem(at: url)
        wired.persistence.flushOnQuit()

        let second = Wired(store: scratch.store)
        second.persistence.restore(into: second.workspace)

        #expect(second.tabs.count == 1, "the tab did not come back at all")
        #expect(second.tabs.first?.document.text == "an afternoon of unsaved work\n")
        #expect(second.tabs.first?.document.isDirty == true)
        #expect(second.tabs.first?.isDetached == true,
                "the banner is the only thing that says the file is gone")
        #expect(second.tabs.first?.document.url?.canonicalKey == url.canonicalKey,
                "Save As defaults to the old location, so the url has to survive")
    }

    /// `session.json` and `drafts/` are the only inputs to §9 whose shape the
    /// app does not control at read time.
    @Test("A duplicated session id does not make two tabs share one identity")
    func duplicatedSessionIDs() {
        let scratch = Scratch()
        let first = scratch.write("a.md", "alpha\n")
        let second = scratch.write("b.md", "bravo\n")
        let store = scratch.store
        let shared = UUID()
        SessionStore(store: store).saveNow(SessionState(
            tabs: [
                SessionTab(id: shared, path: first.path, syncLine: 1, selectedLocation: 0),
                SessionTab(id: shared, path: second.path, syncLine: 1, selectedLocation: 0),
            ],
            activeTabID: shared
        ))
        // The second tab has unsaved work journalled against the shared id.
        DraftJournal(store: store).writeNow(
            Draft(tabID: shared, path: second.path, text: "unsaved\n"))

        let wired = Wired(store: store)
        wired.persistence.restore(into: wired.workspace)

        #expect(wired.tabs.count == 2)
        #expect(Set(wired.tabs.map(\.id)).count == 2, "two live tabs share one id")

        // The draft belongs to exactly one of them, and closing the other must
        // not delete it — the journal is keyed by the tab id.
        let clean = wired.tabs.first { !$0.document.isDirty }
        #expect(clean != nil)
        if let clean { wired.workspace.removeDiscardingChanges(clean) }
        #expect(wired.persistence.drafts.all().count == 1,
                "closing a clean tab deleted another tab's unsaved work")
    }

    /// §9.2 fingerprints what is on disk. A restored draft's buffer never has
    /// been, and stamping it into the record measured 0.667 containment against
    /// the real file once the draft was discarded — below the 0.80 threshold,
    /// so the record was orphaned and the file's settings went with it.
    @Test("A restored draft does not overwrite the record's fingerprint of the file")
    func restoredDraftKeepsTheFileFingerprint() throws {
        let scratch = Scratch()
        let url = scratch.write("report.md", sampleDocument("Report"))
        let store = scratch.store

        let first = Wired(store: store)
        let tab = first.workspace.open(url)!
        first.settings.set("body.size", .number(22), scope: .document, for: tab)
        tab.document.replaceText(
            "notes to myself\nnothing\nin\ncommon\nwith\nthe file\n", markingDirty: true)
        first.persistence.flushOnQuit()

        let second = Wired(store: store)
        second.persistence.restore(into: second.workspace)
        #expect(second.tabs.count == 1)

        // The reader looks at the recovered draft and throws it away; the file
        // is renamed later, as §9.2's first acceptance criterion has it.
        second.workspace.removeDiscardingChanges(second.tabs[0])
        let renamed = scratch.root.appendingPathComponent("report-final.md")
        try FileManager.default.moveItem(at: url, to: renamed)

        let third = Wired(store: store)
        let reopened = third.workspace.open(renamed)!
        #expect(third.settings.effective("body.size", for: reopened) == .number(22),
                "the record was fingerprinted from text that was never on disk")
    }

    /// §9.3: "order and selection persist across launches". Both survived only
    /// a clean quit, where `flushOnQuit` happens to write the current state.
    @Test("Reordering and selecting a tab schedule a session save")
    func orderAndSelectionSchedule() async {
        let scratch = Scratch()
        let first = scratch.write("a.md", "alpha\n")
        let second = scratch.write("b.md", "bravo\n")
        let store = scratch.store
        let wired = Wired(store: store, sessionDelay: .zero)
        wired.workspace.open(first)
        wired.workspace.open(second)

        wired.workspace.move(from: 1, to: 0)
        await settle {
            SessionStore(store: store).load().tabs.map(\.path) == [second.path, first.path]
        }

        wired.workspace.selectTab(at: 1)
        await settle {
            SessionStore(store: store).load().activeTabID == wired.tabs[1].id
        }
    }
}

// MARK: - Settings across a relaunch

@MainActor
@Suite("Settings persistence (§8.1, §9.1)")
struct SettingsPersistenceTests {
    /// §9.2's resolution step 3: "and a new record is created on first
    /// override". Opening a file creates nothing, so a reader who raises the
    /// font size in §8.2's window and never presses ⌘S — which a reader has no
    /// reason to do — used to lose it at the next launch.
    @Test("A document override survives a relaunch with no save at all")
    func overridesRoundTrip() {
        let scratch = Scratch()
        let url = scratch.write("doc.md", sampleDocument("Doc"))
        let store = scratch.store

        let wired = Wired(store: store)
        let tab = wired.workspace.open(url)!
        #expect(tab.recordID == nil, "opening a file created a record")
        wired.settings.set("body.size", .number(23), scope: .document, for: tab)
        #expect(tab.recordID != nil, "the first override created no record")

        let second = Wired(store: store)
        let reopened = second.workspace.open(url)!

        #expect(second.settings.effective("body.size", for: reopened) == .number(23))
        #expect(second.settings.effective("body.size", for: nil) == .number(16), "the global moved")
    }

    /// §9.6: an untitled document has no path to key a record by, so its
    /// overrides stay in memory until the first save adopts them.
    @Test("An untitled document's overrides are held in memory, then adopted on save")
    func untitledOverridesAreAdoptedOnSave() {
        let scratch = Scratch()
        let store = scratch.store
        let wired = Wired(store: store)
        let tab = wired.workspace.newDocument()
        wired.settings.set("body.size", .number(27), scope: .document, for: tab)

        #expect(tab.recordID == nil)
        #expect(wired.persistence.records.records.isEmpty, "an untitled document got a record")

        let url = scratch.root.appendingPathComponent("named.md")
        #expect(wired.workspace.save(tab, to: url))
        #expect(wired.persistence.records.record(forPath: url)?.overrides["body.size"]
                == .number(27))
    }

    /// The other half of step 3: no override, no record. Reverting the last one
    /// must not leave an empty record behind either.
    @Test("A file that overrides nothing has no record")
    func noOverrideNoRecord() {
        let scratch = Scratch()
        let url = scratch.write("plain.md", sampleDocument("Plain"))
        let wired = Wired(store: scratch.store)
        let tab = wired.workspace.open(url)!

        wired.settings.resetDocument(tab)
        #expect(wired.persistence.records.records.isEmpty)

        wired.settings.set("body.size", .number(21), scope: .document, for: tab)
        wired.settings.revert("body.size", for: tab)
        #expect(wired.persistence.records.record(forPath: url)?.overrides.isEmpty == true,
                "the record kept an override that was reverted")
    }

    /// §9.6's Save As onto a file that already has a record: the record follows
    /// the tab, and the one it replaced goes. Two records for one path left
    /// `record(forPath:)` handing the reopened file the settings of the
    /// document that had been overwritten.
    @Test("Save As over a file with a record does not leave two claiming its path")
    func saveAsOverAnExistingRecord() {
        let scratch = Scratch()
        let target = scratch.write("target.md", sampleDocument("Target"))
        let store = scratch.store

        let first = Wired(store: store)
        let victim = first.workspace.open(target)!
        first.settings.set("body.size", .number(11), scope: .document, for: victim)
        first.workspace.removeDiscardingChanges(victim)

        // A different document, saved over it.
        let replacement = first.workspace.newDocument()
        replacement.document.replaceText(sampleDocument("Replacement"), markingDirty: true)
        first.settings.set("body.size", .number(29), scope: .document, for: replacement)
        #expect(first.workspace.save(replacement, to: target))

        let records = first.persistence.records.records
            .filter { $0.url.canonicalKey == target.canonicalKey }
        #expect(records.count == 1, "two records claim one path")

        let second = Wired(store: store)
        let reopened = second.workspace.open(target)!
        #expect(second.settings.effective("body.size", for: reopened) == .number(29),
                "the file came back with the settings of the document it replaced")
    }

    @Test("Global defaults survive a relaunch")
    func globalsRoundTrip() {
        let scratch = Scratch()
        let store = scratch.store
        let settings = SettingsStore(store: store)
        settings.set("page.measure", .number(55), scope: .global, for: nil)
        #expect(SettingsStore(store: store).global("page.measure") == .number(55))
    }
}

// MARK: - §9 Store

@Suite("The store on disk (§9)")
struct AppStoreTests {
    /// §9: "All writes atomic (write-temp-then-rename) so a crash mid-write
    /// cannot corrupt the store." Two successful writes and a `.tmp` grep never
    /// asserted that — with `writeAtomically` replaced by a plain
    /// `data.write(to:)` the whole suite stayed green.
    @Test("A failed write leaves the previous file intact")
    func atomicity() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdviewer-atomic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(root: root)

        try store.write(["a": SettingValue.number(1)], to: store.settingsFile)
        #expect(store.read([String: SettingValue].self, from: store.settingsFile)?["a"] == .number(1))
        let original = try Self.inode(of: store.settingsFile)

        try store.write(["a": SettingValue.number(2)], to: store.settingsFile)
        #expect(store.read([String: SettingValue].self, from: store.settingsFile)?["a"] == .number(2))
        // A reader never sees a half-written file because the destination is
        // never the file being written: the bytes land elsewhere and are moved
        // into place, which is a new inode every time.
        #expect(try Self.inode(of: store.settingsFile) != original,
                "the destination was written in place")

        // A directory nothing may create a file in. The temporary write fails,
        // and the previous file has to survive it — where a plain, in-place
        // write would truncate the destination and succeed.
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }

        #expect(throws: (any Error).self) {
            try store.write(["a": SettingValue.number(3)], to: store.settingsFile)
        }
        #expect(store.read([String: SettingValue].self, from: store.settingsFile)?["a"] == .number(2),
                "a failed write destroyed the file it could not replace")

        // No temporary files left behind to be mistaken for a store file.
        let leftovers = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        #expect(!leftovers.contains { $0.hasSuffix(".tmp") })
    }

    private static func inode(of url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return attributes[.systemFileNumber] as? UInt64 ?? 0
    }
}

// MARK: - §9.4 Vault

@MainActor
@Suite("Vault index and wiki-links (§9.4)")
struct VaultTests {
    @Test("Exact and case-insensitive stem resolution")
    func resolution() {
        let scratch = Scratch()
        let vaultRoot = scratch.root.appendingPathComponent("vault")
        let nested = vaultRoot.appendingPathComponent("work/notes")
        try? FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try? "a".write(to: vaultRoot.appendingPathComponent("Report.md"), atomically: true, encoding: .utf8)
        try? "b".write(to: nested.appendingPathComponent("minutes.md"), atomically: true, encoding: .utf8)

        let index = VaultIndex()
        index.setRoot(vaultRoot)

        #expect(index.resolve("Report")?.lastPathComponent == "Report.md")
        #expect(index.resolve("report")?.lastPathComponent == "Report.md", "case-insensitive pass")
        #expect(index.resolve("nothing here") == nil)
    }

    /// §9.4's third pass, on a fixture where the first two cannot answer for it.
    /// With one `minutes.md` in the vault, `[[notes/minutes]]` is satisfied by
    /// the exact-stem pass, and the suffix branch could be deleted outright with
    /// every test still green.
    @Test("A path-qualified target names the file that path names")
    func suffixPass() {
        let scratch = Scratch()
        let vaultRoot = scratch.root.appendingPathComponent("vault")
        for directory in ["archive", "current", "notes"] {
            try? FileManager.default.createDirectory(
                at: vaultRoot.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        for path in ["archive/report.md", "current/report.md", "notes/report.v2.md"] {
            try? "x".write(to: vaultRoot.appendingPathComponent(path),
                           atomically: true, encoding: .utf8)
        }
        let index = VaultIndex()
        index.setRoot(vaultRoot)

        #expect(index.resolve("current/report")?.path.hasSuffix("current/report.md") == true)
        #expect(index.resolve("archive/report")?.path.hasSuffix("archive/report.md") == true)
        // A dotted stem is filed under `report.v2`, which `deletingPathExtension`
        // never asks for: the suffix pass is the only one that can answer it.
        #expect(index.resolve("notes/report.v2")?.lastPathComponent == "report.v2.md")
        // Two files share this stem, so a bare `[[report]]` is ambiguous. It
        // still has to answer the *same* way on the next launch: the directory
        // enumerator's order does not, which is why the index sorts.
        #expect(index.resolve("report")?.path.hasSuffix("archive/report.md") == true)
        index.rescan()
        #expect(index.resolve("report")?.path.hasSuffix("archive/report.md") == true)
        // Ambiguity in the suffix pass resolves to nothing rather than a guess.
        #expect(index.resolve("report/report") == nil)
    }

    @Test("A document outside the vault resolves against its own directory")
    func fallback() {
        let scratch = Scratch()
        scratch.write("sibling.md", "text")
        let index = VaultIndex()
        index.setRoot(nil)
        #expect(index.resolve("sibling", relativeTo: scratch.root) != nil)
        #expect(index.resolve("sibling") == nil)
    }

    /// A ⌘N document reaches the tab array through `insert` like any other, so
    /// §9's per-tab wiring reaches it too. Hung off `open` alone, a new note
    /// rendered every `[[link]]` broken for the whole session, whatever the
    /// vault held.
    @Test("A new document resolves wiki-links against the vault")
    func newDocumentResolvesWikiLinks() {
        let scratch = Scratch()
        let vaultRoot = scratch.root.appendingPathComponent("vault")
        try? FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
        try? "a".write(to: vaultRoot.appendingPathComponent("Target.md"),
                       atomically: true, encoding: .utf8)

        let wired = Wired(store: scratch.store)
        wired.settings.set("app.vaultRoot", .text(vaultRoot.path), scope: .global, for: nil)
        wired.persistence.applyVaultRoot()

        let tab = wired.workspace.newDocument()
        #expect(tab.wikiResolver.exists("Target"))
    }

    /// §9.4's fallback resolves against the document's *own* directory, and the
    /// shipped default configures no vault at all — so a save is what gives an
    /// untitled note a directory to resolve against, and Save As moves it.
    @Test("Saving a document re-points its wiki resolution at the new directory")
    func savingRepointsTheResolver() {
        let scratch = Scratch()
        let notes = scratch.root.appendingPathComponent("notes")
        try? FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try? "a".write(to: notes.appendingPathComponent("sibling.md"),
                       atomically: true, encoding: .utf8)

        let wired = Wired(store: scratch.store)          // no vault, as shipped
        let tab = wired.workspace.newDocument()
        tab.document.replaceText("See [[sibling]].\n", markingDirty: true)
        #expect(!tab.wikiResolver.exists("sibling"), "an unsaved document has no directory")

        #expect(wired.workspace.save(tab, to: notes.appendingPathComponent("new.md")))
        #expect(tab.wikiResolver.exists("sibling"),
                "the resolver still points at wherever the document used to be")
    }

    @Test("Resolution reaches the rendered page")
    func rendersResolved() {
        let scratch = Scratch()
        let vaultRoot = scratch.root.appendingPathComponent("vault")
        try? FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
        try? "a".write(to: vaultRoot.appendingPathComponent("Target.md"), atomically: true, encoding: .utf8)
        let index = VaultIndex()
        index.setRoot(vaultRoot)

        let resolved = MarkdownPipeline.render("See [[Target]].", wiki: index.resolver(relativeTo: nil))
        #expect(resolved.html.contains("wikilink"))
        #expect(!resolved.html.contains("broken"), "a file that exists rendered as broken")

        let missing = MarkdownPipeline.render("See [[Absent]].", wiki: index.resolver(relativeTo: nil))
        #expect(missing.html.contains("broken"))
    }
}
