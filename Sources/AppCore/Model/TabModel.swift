import Foundation
import Observation

/// One open document in the tab strip, plus the view state that must survive
/// a tab switch (§2.4). The panes are built once and rebound, so the caret and
/// both scroll positions are restored from here rather than lost.
@MainActor
@Observable
public final class TabModel: Identifiable {
    /// Assigned rather than generated when a tab is restored: the draft
    /// journal is keyed by this, so a restored tab must keep the id whose
    /// draft it just adopted (§9.3).
    public let id: UUID
    public let document: Document

    public var selectedRange = NSRange(location: 0, length: 0)

    /// Where both panes sit, as a fractional *source line* (§7.2) — not as
    /// pixels. TextKit 2's height estimates are replaced as more of the
    /// document is laid out, so the same offset means a different line before
    /// and after a tab switch: 2794 px read as line 183.5 going out and 151.1
    /// coming back. A line survives that, and it is also what the preview
    /// needs, since its shell is reloaded on a switch and starts at the top.
    public var syncLine: Double = 1

    /// §8.3's structural settings, resolved for this document. Changing one
    /// cannot be a restyle — the markup itself differs — so it re-renders and
    /// lets §4.2's morph patch in just the nodes that changed.
    /// §9.4, resolved for this document's directory. Re-rendering on a change
    /// is the vault index's job — it fires when the tree changes.
    @ObservationIgnored public var wikiResolver: WikiResolver = .none

    public var renderOptions = RenderOptions() {
        didSet {
            guard renderOptions != oldValue else { return }
            scheduleRender(debounce: .zero)
        }
    }

    /// The §9.1 record backing this tab, once it has one — a cache of the id
    /// `DocumentRecords` answered with, not the authority on which record owns
    /// the path. A document has none until it is saved or overrides a setting
    /// (§9.2's resolution step 3), and an untitled one holds its overrides in
    /// memory whatever it overrides (§9.6).
    public var recordID: UUID?

    /// §6.5 ignores raised before this document has a §9.1 record — an
    /// untitled document has none until first save (§9.6), and an ignore made
    /// meanwhile must not be lost.
    public var pendingIgnores: [IgnoredSubstitution] = []

    /// §9.3: the buffer is intact but has no backing file. The tab keeps its
    /// content and its dirty state; ⌘S opens Save As rather than silently
    /// recreating the file.
    public var isDetached = false

    /// §9.3: the file is there, and this app cannot read it — a permission
    /// change, or bytes that will not decode. Distinct from `isDetached`,
    /// which means there is no file: a `chmod 000` reported "no longer there"
    /// about a file sitting in plain view, and while that banner was up ⌘S was
    /// diverted to Save As, steering the reader into writing a duplicate.
    public var isUnreadable = false

    /// §9.3: the last launch died rendering this document, so it has been
    /// restored without a preview rather than taking the app down again. The
    /// buffer is whole and editable; the banner offers to try the render.
    public var renderSuspended = false

    /// §11: this document was made for the reader to type into, so the source
    /// pane takes the keyboard as soon as it is on screen — ⌘N inherits the
    /// focus of whichever pane was in front otherwise, and from the preview
    /// side that means the new document silently swallows everything typed
    /// into it. Consumed by the editor on the update that shows this tab.
    /// Not observable: it is set and cleared during a view update, and it
    /// decides nothing that is drawn.
    @ObservationIgnored public var wantsEditorFocus = false

    /// §9.3's crash-safe restore. Called with `true` before the render is
    /// entered and `false` once it has come back; `Persistence` installs it,
    /// and it stays nil in a test with no store behind it.
    @ObservationIgnored public var renderBreadcrumb: (@MainActor (Bool) -> Void)?

    /// §9.3's non-blocking banner: the file changed underneath a dirty buffer,
    /// so the reader chooses. A clean buffer reloads silently and never sets
    /// this.
    public var externalChange: ExternalChange?

    /// This document's setting overrides (§8.1) — sparse, holding only the
    /// keys it actually overrides so that unoverridden ones keep tracking the
    /// global defaults. M6 persists these against path plus fingerprint.
    public var settingOverrides: [String: SettingValue] = [:]

    public init(document: Document, id: UUID = UUID()) {
        self.document = document
        self.id = id
    }

    // MARK: - Scroll synchronisation (§7)

    /// Per tab, because the driver is a property of what the reader is doing in
    /// this document, not of the app.
    @ObservationIgnored public let sync = ScrollSynchroniser()

    /// The two panes are separate representables and cannot see each other, so
    /// each registers how it is driven and calls the other through the tab.
    ///
    /// Both are re-registered on every update, never once at creation: one
    /// editor and one web view serve every tab, so a switch rebinds them
    /// without either representable passing through `makeNSView` again (§2.4).
    /// §11: moves first-responder status between the two panes. Registered by
    /// the source pane, which is the only side that can ask AppKit to make
    /// something else first responder.
    @ObservationIgnored public var focusOtherPane: (() -> Void)?

    @ObservationIgnored public var movePreview: ((ScrollTarget) -> Void)?
    @ObservationIgnored public var moveEditor: ((ScrollTarget) -> Void)?

    // MARK: - Typography (§6.5)

    /// What the tool would change in this document, as of the last recount.
    /// §6.5's toolbar shows the count and uses it as the *fix all* control.
    public private(set) var suggestions: [Substitution] = []

    @ObservationIgnored private var recountTask: Task<Void, Never>?

    /// Recomputes §6.5's count, debounced and off the main actor.
    ///
    /// It is a full lex of the document — the same one ⌃⌘T runs — so it cannot
    /// ride the keystroke path (§12). Debounced like §4.2's render, and
    /// cancelled by the next keystroke, so a burst of typing costs one pass.
    public func recountSuggestions(
        rules: TypographyRules, ignores: [IgnoredSubstitution],
        debounce: Duration = .milliseconds(200)
    ) {
        recountTask?.cancel()
        let source = document.text
        recountTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
                if Task.isCancelled { return }
            }
            let found = await Task.detached(priority: .utility) {
                TypographyEngine.substitutions(in: source, rules: rules, ignores: ignores)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.suggestions = found
        }
    }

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

    /// §8.5's preview debounce. Stored rather than passed, because the render
    /// is scheduled from several places that have no view of the settings.
    public var renderDebounce: Duration = .milliseconds(120)

    /// Debounced by default (§4.2); `debounce: .zero` renders immediately, for
    /// the initial load where there is nothing to coalesce.
    public func scheduleRender(debounce: Duration? = nil) {
        // §9.3: this document was being rendered when the app last died. Until
        // the reader asks for it again, rendering it is how the app dies again.
        guard !renderSuspended else { return }
        let debounce = debounce ?? renderDebounce
        renderTask?.cancel()
        renderGeneration += 1
        let generation = renderGeneration
        let source = document.text
        let options = renderOptions
        let wiki = wikiResolver
        let delay = renderDelay

        renderTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
                if Task.isCancelled { return }
            }
            // §9.3: on disk *before* the call that may not return. A render
            // that overflows its stack takes the process with it, and this is
            // the only record left that it was this document (§3.6).
            self?.renderBreadcrumb?(true)
            // The AST is built, used and discarded inside this call; only the
            // Sendable RenderResult crosses back (§3.6).
            let result = await Task.detached(priority: .userInitiated) {
                MarkdownPipeline.render(source, options: options, wiki: wiki)
            }.value
            // Cancellation does not reach the detached child, so this runs for
            // a superseded render too — which is what keeps the breadcrumb from
            // accumulating a key per keystroke.
            self?.renderBreadcrumb?(false)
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

/// §9.3: what the banner over a dirty tab is offering.
public struct ExternalChange: Equatable, Sendable {
    public var detectedAt: Date

    public init(detectedAt: Date = Date()) {
        self.detectedAt = detectedAt
    }
}
