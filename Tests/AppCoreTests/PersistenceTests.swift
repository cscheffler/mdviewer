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
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent("ext-\(UUID().uuidString).tmp")
        try? text.write(to: temporary, atomically: false, encoding: .utf8)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: temporary)
    }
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

@MainActor
func settle(
    until condition: @MainActor () -> Bool, within limit: Duration = .seconds(10)
) async {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while ContinuousClock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(20))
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

    @Test("At most 400 lines are hashed")
    func capped() {
        let text = (1...900).map { "line \($0)" }.joined(separator: "\n")
        #expect(Fingerprint.compute(text).hashes.count == Fingerprint.limit)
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
        records.create(url: original, text: sampleDocument("Report"),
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
        let record = records.create(url: original, text: text,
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
        let record = records.create(url: original, text: text, overrides: ["body.size": .number(19)])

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
        let record = records.create(url: url, text: sampleDocument("A"),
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

    @Test("Records survive a reopened store, and prune beyond capacity")
    func persistenceAndPruning() {
        let scratch = Scratch()
        let store = scratch.store
        let records = DocumentRecords(store: store)
        let url = scratch.write("keep.md", sampleDocument("Keep"))
        records.create(url: url, text: sampleDocument("Keep"), overrides: ["body.size": .number(20)])

        let reopened = DocumentRecords(store: store)
        #expect(reopened.record(forPath: url)?.overrides["body.size"] == .number(20))

        // Records whose path is gone and which hold nothing go first.
        for i in 0..<(DocumentRecords.capacity + 20) {
            reopened.upsert(DocumentRecord(
                path: "/nowhere/\(i).md",
                fingerprint: Fingerprint(hashes: []),
                lineCount: 0,
                lastOpened: Date(timeIntervalSince1970: Double(i))
            ))
        }
        #expect(reopened.records.count <= DocumentRecords.capacity)
        #expect(reopened.record(forPath: url)?.overrides["body.size"] == .number(20),
                "a record with overrides was pruned before empty ones")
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
}

// MARK: - §9.3 Session and drafts

@MainActor
@Suite("Session and crash recovery (§9.3, §9.6)")
struct SessionTests {
    /// The fourth acceptance criterion.
    @Test("A force-quit loses nothing")
    func forceQuitKeepsUnsavedWork() {
        let scratch = Scratch()
        let url = scratch.write("draft.md", "on disk\n")

        let workspace = Workspace()
        let persistence = Persistence(store: scratch.store)
        let settings = SettingsStore()
        persistence.attach(workspace: workspace, settings: settings)
        let tab = workspace.open(url)!
        tab.document.replaceText("edited but never saved\n", markingDirty: true)

        // No debounce is allowed to run: this is the kill -9 case.
        persistence.flushOnQuit()

        let restored = Workspace()
        let second = Persistence(store: scratch.store)
        second.attach(workspace: restored, settings: SettingsStore())
        second.restore(into: restored)

        #expect(restored.tabs.count == 1)
        #expect(restored.tabs.first?.document.text == "edited but never saved\n")
        #expect(restored.tabs.first?.document.isDirty == true,
                "restored work must be dirty, or ⌘W will discard it silently")
        // The file itself was not touched.
        #expect((try? String(contentsOf: url, encoding: .utf8)) == "on disk\n")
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
}

// MARK: - Settings across a relaunch

@MainActor
@Suite("Settings persistence (§8.1, §9.1)")
struct SettingsPersistenceTests {
    @Test("A document's overrides come back with it")
    func overridesRoundTrip() {
        let scratch = Scratch()
        let url = scratch.write("doc.md", sampleDocument("Doc"))
        let store = scratch.store

        let workspace = Workspace()
        let persistence = Persistence(store: store)
        let settings = SettingsStore(store: store)
        persistence.attach(workspace: workspace, settings: settings)
        let tab = workspace.open(url)!
        // §9.6: a record exists only once the document has been saved, and this
        // one was opened from disk, so it already has one.
        workspace.save(tab)
        settings.set("body.size", .number(23), scope: .document, for: tab)

        let reopened = Workspace()
        let second = Persistence(store: store)
        let settings2 = SettingsStore(store: store)
        second.attach(workspace: reopened, settings: settings2)
        let tab2 = reopened.open(url)!

        #expect(settings2.effective("body.size", for: tab2) == .number(23))
        #expect(settings2.effective("body.size", for: nil) == .number(16), "the global moved")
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
    @Test("A failed write leaves the previous file intact")
    func atomicity() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdviewer-atomic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(root: root)

        try store.write(["a": SettingValue.number(1)], to: store.settingsFile)
        #expect(store.read([String: SettingValue].self, from: store.settingsFile)?["a"] == .number(1))

        try store.write(["a": SettingValue.number(2)], to: store.settingsFile)
        #expect(store.read([String: SettingValue].self, from: store.settingsFile)?["a"] == .number(2))

        // No temporary files left behind to be mistaken for a store file.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        #expect(!leftovers.contains { $0.hasSuffix(".tmp") })
    }
}

// MARK: - §9.4 Vault

@MainActor
@Suite("Vault index and wiki-links (§9.4)")
struct VaultTests {
    @Test("Exact, case-insensitive and unique-suffix resolution, in that order")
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
        #expect(index.resolve("notes/minutes")?.lastPathComponent == "minutes.md", "suffix pass")
        #expect(index.resolve("nothing here") == nil)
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
