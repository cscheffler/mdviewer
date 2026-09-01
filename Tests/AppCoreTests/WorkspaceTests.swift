import Foundation
import Testing
@testable import AppCore

@MainActor
private func writeTemp(_ contents: String = "# hello\n", name: String = "doc.md") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mdv-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try contents.write(to: url, atomically: true, encoding: .utf8)
    return url
}

@MainActor
@Suite("Workspace tabs and document lifecycle")
struct WorkspaceTests {
    /// SPEC 9.5: two tabs over one path would each journal drafts and each
    /// write on ⌘S, so the second save would discard the first's edits.
    @Test("Opening the same file twice focuses the existing tab")
    func deduplicatesByPath() throws {
        let workspace = Workspace()
        let url = try writeTemp()

        let first = workspace.open(url)
        let second = workspace.open(url)

        #expect(workspace.tabs.count == 1)
        #expect(first?.id == second?.id)
        #expect(workspace.activeTabID == first?.id)
    }

    @Test("Deduplication resolves symlinks")
    func deduplicatesThroughSymlink() throws {
        let workspace = Workspace()
        let real = try writeTemp()
        let link = real.deletingLastPathComponent().appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        workspace.open(real)
        workspace.open(link)

        #expect(workspace.tabs.count == 1)
    }

    /// One alert slot, assigned inside the loop, meant the reader heard about
    /// the *last* failure only. Verified with three files, two of them
    /// unreadable: one alert, naming the second, and the first file's absence
    /// from the tab strip was the only sign it had not opened. A mixed Finder
    /// drag reaches this path with no type filtering at all.
    @Test("Several files that fail to open are reported together")
    func everyFailureIsReported() throws {
        let workspace = Workspace()
        let good = try writeTemp(name: "good.md")
        let bad1 = try writeTemp(name: "bad1.md")
        let bad2 = try writeTemp(name: "bad2.md")
        for bad in [bad1, bad2] {
            try Data([0x00, 0xFF, 0xFE, 0x00, 0x01]).write(to: bad)
        }

        workspace.open([bad1, good, bad2])

        #expect(workspace.tabs.map(\.title) == ["good.md"])
        guard case .notice(let title, let detail)? = workspace.alert else {
            Issue.record("one alert for two failures: \(String(describing: workspace.alert))")
            return
        }
        #expect(title.contains("2 files"))
        #expect(detail.contains("bad1.md"), "the first failure was swallowed")
        #expect(detail.contains("bad2.md"))
    }

    /// A single failure still reads as one plain message, not as a list of one.
    @Test("One file that fails to open is reported on its own terms")
    func oneFailureIsAMessage() throws {
        let workspace = Workspace()
        let bad = try writeTemp(name: "bad.md")
        try Data([0x00, 0xFF, 0xFE, 0x00, 0x01]).write(to: bad)

        workspace.open([bad])

        guard case .message? = workspace.alert else {
            Issue.record("expected a plain message, got \(String(describing: workspace.alert))")
            return
        }
        #expect(workspace.tabs.isEmpty)
    }

    /// SPEC 9.5: several files open in the order Finder supplies them, with
    /// the first active.
    @Test("Opening several files keeps their order and activates the first")
    func opensManyInOrder() throws {
        let workspace = Workspace()
        let a = try writeTemp(name: "a.md")
        let b = try writeTemp(name: "b.md")
        let c = try writeTemp(name: "c.md")

        workspace.open([a, b, c])

        #expect(workspace.tabs.map(\.title) == ["a.md", "b.md", "c.md"])
        #expect(workspace.activeTab?.title == "a.md")
    }

    /// A drop on the tab strip inserts at the drop position (§9.5).
    @Test("Opening at an index inserts there")
    func opensAtDropPosition() throws {
        let workspace = Workspace()
        let a = try writeTemp(name: "a.md")
        let b = try writeTemp(name: "b.md")
        let c = try writeTemp(name: "c.md")
        let d = try writeTemp(name: "d.md")
        workspace.open([a, b])

        workspace.open([c, d], at: 1)

        #expect(workspace.tabs.map(\.title) == ["a.md", "c.md", "d.md", "b.md"])
    }

    @Test("Untitled documents are numbered, reusing freed names")
    func numbersUntitledDocuments() {
        let workspace = Workspace()
        let first = workspace.newDocument()
        let second = workspace.newDocument()

        #expect(first.title == "Untitled")
        #expect(second.title == "Untitled 2")

        workspace.removeDiscardingChanges(first)
        #expect(workspace.newDocument().title == "Untitled")
    }

    /// SPEC 9.6: the window stays open on an empty state; it does not close.
    @Test("Closing the last tab empties the workspace")
    func closingLastTabEmpties() {
        let workspace = Workspace()
        let tab = workspace.newDocument()

        workspace.removeDiscardingChanges(tab)

        #expect(workspace.isEmpty)
        #expect(workspace.activeTabID == nil)
    }

    @Test("Closing the active tab activates a neighbour")
    func closingActivatesNeighbour() {
        let workspace = Workspace()
        let a = workspace.newDocument()
        let b = workspace.newDocument()
        workspace.activeTabID = a.id

        workspace.removeDiscardingChanges(a)

        #expect(workspace.activeTabID == b.id)
    }

    @Test("An untouched untitled document closes without prompting")
    func untouchedUntitledClosesSilently() {
        let workspace = Workspace()
        let tab = workspace.newDocument()
        #expect(!workspace.needsSavePrompt(tab))

        tab.document.storage.append(NSAttributedString(string: "x"))
        #expect(workspace.needsSavePrompt(tab))
    }

    /// SPEC 9.6: Save As onto a path open elsewhere would break the
    /// one-tab-per-path invariant, and the refusal names the tab holding it.
    @Test("Save As onto an already-open path is refused, naming the tab")
    func refusesSaveAsOntoOpenPath() throws {
        let workspace = Workspace()
        let existing = try writeTemp(name: "taken.md")
        let holder = workspace.open(existing)
        let untitled = workspace.newDocument()

        #expect(workspace.tabBlockingSaveAs(of: untitled, to: existing) != nil)
        #expect(!workspace.save(untitled, to: existing))

        guard case .pathAlreadyOpen(let clash, let url)? = workspace.alert else {
            Issue.record("expected a pathAlreadyOpen alert, got \(String(describing: workspace.alert))")
            return
        }
        #expect(clash === holder)
        #expect(url == existing)
    }

    @Test("Saving an untitled document attaches it to its new path")
    func savingUntitledAttachesPath() throws {
        let workspace = Workspace()
        let tab = workspace.newDocument()
        tab.document.replaceText("# written\n", markingDirty: true)
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: target) }

        #expect(workspace.save(tab, to: target))
        #expect(!tab.document.isUntitled)
        #expect(!tab.document.isDirty)
        #expect(tab.title == target.lastPathComponent)
        #expect(try String(contentsOf: target, encoding: .utf8) == "# written\n")
    }

    /// SPEC 9.6 / 13: Save As re-points the tab and leaves the original file
    /// exactly as it was, so §9.2 can later treat it as a separate document.
    @Test("Save As leaves the original file untouched")
    func saveAsLeavesOriginalAlone() throws {
        let workspace = Workspace()
        let original = try writeTemp("# original\n", name: "original.md")
        let tab = try #require(workspace.open(original))
        tab.document.replaceText("# edited\n", markingDirty: true)
        let target = original.deletingLastPathComponent().appendingPathComponent("copy.md")

        #expect(workspace.save(tab, to: target))

        #expect(try String(contentsOf: original, encoding: .utf8) == "# original\n")
        #expect(try String(contentsOf: target, encoding: .utf8) == "# edited\n")
        #expect(tab.document.url == target)
    }

    /// SPEC 3.1: a write that cannot be lossless leaves the file alone and
    /// offers UTF-8 instead of writing "?" over the characters that did not fit.
    @Test("A refused encode leaves the file on disk untouched")
    func refusedEncodeKeepsFile() throws {
        let workspace = Workspace()
        let original = "caf\u{E9}\n".data(using: .isoLatin1)!
        let url = try writeTemp(name: "latin.md")
        try original.write(to: url)
        let tab = try #require(workspace.open(url))
        // The detector settles on one of the Latin-1 family; either way the
        // emoji below has no representation in it.
        #expect(tab.document.encoding != .utf8)

        tab.document.replaceText("café 😀\n", markingDirty: true)
        #expect(!workspace.save(tab))
        #expect(try Data(contentsOf: url) == original)
        #expect(tab.document.isDirty)

        guard case .encodingCannotRepresent(let alerted, _, let encoding)? = workspace.alert else {
            Issue.record("expected an encodingCannotRepresent alert")
            return
        }
        #expect(alerted === tab)
        #expect(encoding == tab.document.encoding)

        DocumentActions.saveAsUTF8(tab, to: nil, in: workspace)
        #expect(try String(contentsOf: url, encoding: .utf8) == "café 😀\n")
        #expect(!tab.document.isDirty)
    }

    @Test("Tab cycling wraps in both directions")
    func cyclesTabs() {
        let workspace = Workspace()
        let a = workspace.newDocument()
        let b = workspace.newDocument()
        workspace.activeTabID = a.id

        workspace.cycleTab(by: -1)
        #expect(workspace.activeTabID == b.id)
        workspace.cycleTab(by: 1)
        #expect(workspace.activeTabID == a.id)
    }

    /// Drag-to-reorder and its keyboard equivalent (§9.3).
    @Test("Tabs reorder, by drag position and by keyboard")
    func reordersTabs() {
        let workspace = Workspace()
        let a = workspace.newDocument()
        let b = workspace.newDocument()
        let c = workspace.newDocument()

        workspace.move(from: 2, to: 0)
        #expect(workspace.tabs.map(\.id) == [c.id, a.id, b.id])

        workspace.activeTabID = c.id
        workspace.moveActiveTab(by: 1)
        #expect(workspace.tabs.map(\.id) == [a.id, c.id, b.id])
        workspace.moveActiveTab(by: -1)
        #expect(workspace.tabs.map(\.id) == [c.id, a.id, b.id])

        // Out of range does nothing.
        workspace.moveActiveTab(by: -1)
        workspace.move(from: 9, to: 0)
        #expect(workspace.tabs.map(\.id) == [c.id, a.id, b.id])
    }

    @Test("Opening an unreadable file reports instead of throwing")
    func reportsUnreadableFile() {
        let workspace = Workspace()
        let missing = URL(fileURLWithPath: "/nonexistent/nope.md")

        #expect(workspace.open(missing) == nil)
        #expect(workspace.tabs.isEmpty)
        if case .message? = workspace.alert {} else {
            Issue.record("expected a message alert")
        }
    }
}

/// The inbox is a process-wide singleton, so these run one at a time.
@MainActor
@Suite("Launch inbox", .serialized)
struct LaunchInboxTests {
    /// SPEC 9.5: `application(_:open:)` can fire before the workspace exists.
    /// The queued documents must arrive in order, and must surface the window
    /// exactly as a later one would.
    @Test("URLs received before the workspace attaches are delivered in order")
    func queuesUntilAttached() throws {
        let raised = Counter()
        MainWindow.raise = { raised.count += 1 }
        defer { MainWindow.raise = nil }

        let a = try writeTemp(name: "a.md")
        let b = try writeTemp(name: "b.md")
        LaunchInbox.shared.receive([a, b])

        let workspace = Workspace()
        #expect(workspace.isEmpty)

        LaunchInbox.shared.attach(workspace)

        #expect(workspace.tabs.map(\.title) == ["a.md", "b.md"])
        #expect(workspace.activeTab?.title == "a.md")
        #expect(raised.count == 1)
    }

    @Test("URLs received after attaching open straight away")
    func deliversAfterAttach() throws {
        let raised = Counter()
        MainWindow.raise = { raised.count += 1 }
        defer { MainWindow.raise = nil }

        let workspace = Workspace()
        LaunchInbox.shared.attach(workspace)
        #expect(raised.count == 0)

        LaunchInbox.shared.receive([try writeTemp(name: "later.md")])

        #expect(workspace.tabs.map(\.title) == ["later.md"])
        #expect(raised.count == 1)
    }
}

@MainActor
private final class Counter {
    var count = 0
}
