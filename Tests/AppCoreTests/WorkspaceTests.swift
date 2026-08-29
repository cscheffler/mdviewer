import Foundation
import Testing
@testable import AppCore

@MainActor
@Suite("Workspace tabs and document lifecycle")
struct WorkspaceTests {
    private func writeTemp(_ contents: String = "# hello\n", name: String = "doc.md") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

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

    @Test("Opening several files activates the first")
    func opensManyActivatingFirst() throws {
        let workspace = Workspace()
        let a = try writeTemp(name: "a.md")
        let b = try writeTemp(name: "b.md")

        workspace.open([a, b])

        #expect(workspace.tabs.count == 2)
        #expect(workspace.activeTab?.document.url?.lastPathComponent == "a.md")
    }

    @Test("Untitled documents are numbered, reusing freed names")
    func numbersUntitledDocuments() {
        let workspace = Workspace()
        let first = workspace.newDocument()
        let second = workspace.newDocument()

        #expect(first.title == "Untitled")
        #expect(second.title == "Untitled 2")

        workspace.close(first)
        #expect(workspace.newDocument().title == "Untitled")
    }

    /// SPEC 9.6: the window stays open on an empty state; it does not close.
    @Test("Closing the last tab empties the workspace")
    func closingLastTabEmpties() {
        let workspace = Workspace()
        let tab = workspace.newDocument()

        workspace.close(tab)

        #expect(workspace.isEmpty)
        #expect(workspace.activeTabID == nil)
    }

    @Test("Closing the active tab activates a neighbour")
    func closingActivatesNeighbour() {
        let workspace = Workspace()
        let a = workspace.newDocument()
        let b = workspace.newDocument()
        workspace.activeTabID = a.id

        workspace.close(a)

        #expect(workspace.activeTabID == b.id)
    }

    @Test("An untouched untitled document closes without prompting")
    func untouchedUntitledClosesSilently() {
        let workspace = Workspace()
        let tab = workspace.newDocument()
        #expect(!workspace.needsSavePrompt(tab))

        tab.document.noteEdited()
        #expect(workspace.needsSavePrompt(tab))
    }

    /// SPEC 9.6: Save As onto a path open elsewhere would break the
    /// one-tab-per-path invariant.
    @Test("Save As onto an already-open path is refused")
    func refusesSaveAsOntoOpenPath() throws {
        let workspace = Workspace()
        let existing = try writeTemp(name: "taken.md")
        workspace.open(existing)
        let untitled = workspace.newDocument()

        #expect(workspace.tabBlockingSaveAs(of: untitled, to: existing) != nil)
        #expect(!workspace.save(untitled, to: existing))
        #expect(workspace.lastError != nil)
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

    @Test("Opening an unreadable file reports instead of throwing")
    func reportsUnreadableFile() {
        let workspace = Workspace()
        let missing = URL(fileURLWithPath: "/nonexistent/nope.md")

        #expect(workspace.open(missing) == nil)
        #expect(workspace.tabs.isEmpty)
        #expect(workspace.lastError != nil)
    }
}

@MainActor
@Suite("Render generation")
struct RenderGenerationTests {
    /// SPEC 3.6: a slow render of an older revision must not land after a
    /// newer one and morph the DOM backwards.
    @Test("A stale generation is not current")
    func staleGenerationRejected() {
        let tab = TabModel(document: Document())
        let first = tab.bumpRenderGeneration()
        let second = tab.bumpRenderGeneration()

        #expect(!tab.isCurrent(generation: first))
        #expect(tab.isCurrent(generation: second))
    }
}
