import Foundation
import Observation

/// One open document in the tab strip, plus the view state that must survive
/// a tab switch (§2.4). The panes are built once and rebound, so the caret and
/// both scroll positions are restored from here rather than lost.
@MainActor
@Observable
public final class TabModel: Identifiable {
    public let id = UUID()
    public let document: Document

    public var selectedRange = NSRange(location: 0, length: 0)
    public var editorScroll: Double = 0
    public var previewScroll: Double = 0

    public init(document: Document) {
        self.document = document
    }

    // MARK: - Scroll synchronisation (§7)

    /// Per tab, because the driver is a property of what the reader is doing in
    /// this document, not of the app.
    @ObservationIgnored public let sync = ScrollSynchroniser()

    /// The two panes are separate representables and cannot see each other, so
    /// each registers how it is driven and calls the other through the tab.
    @ObservationIgnored public var movePreview: ((Double) -> Void)?
    @ObservationIgnored public var moveEditor: ((Double) -> Void)?

    // MARK: - Rendering

    /// Stamped onto each render so a slow render of an older revision cannot
    /// land after a fast render of a newer one and morph the DOM backwards
    /// (§3.6). The race only shows up on large documents.
    public private(set) var renderGeneration = 0
    public private(set) var rendered: RenderResult?

    @ObservationIgnored private var renderTask: Task<Void, Never>?

    /// A test seam, awaited between the render and the hand-back. The ordering
    /// race is invisible without it: with both renders returning immediately the
    /// newer one always lands last anyway, so the generation guard could be
    /// deleted and the test would still pass (§13).
    @ObservationIgnored var renderDelay: @Sendable (Int) async -> Void = { _ in }

    public func isCurrent(generation: Int) -> Bool { generation == renderGeneration }

    /// Debounced by default (§4.2); `debounce: .zero` renders immediately, for
    /// the initial load where there is nothing to coalesce.
    public func scheduleRender(debounce: Duration = .milliseconds(120)) {
        renderTask?.cancel()
        renderGeneration += 1
        let generation = renderGeneration
        let source = document.text
        let delay = renderDelay

        renderTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
                if Task.isCancelled { return }
            }
            // The AST is built, used and discarded inside this call; only the
            // Sendable RenderResult crosses back (§3.6).
            let result = await Task.detached(priority: .userInitiated) {
                MarkdownPipeline.render(source)
            }.value
            await delay(generation)

            guard let self, self.isCurrent(generation: generation) else { return }
            self.rendered = result
        }
    }

    /// §3.4: front matter's `title` names the tab in preference to the file it
    /// came from; the filename is kept for the tooltip, which is the only place
    /// left that still says which file this is. The title arrives with the
    /// first render, so a tab that has never been shown is still its filename.
    public var title: String { rendered?.title ?? document.displayName }

    /// What the tab is showing, whatever it calls itself.
    public var fileName: String { document.displayName }
    public var isDirty: Bool { document.isDirty }
}
