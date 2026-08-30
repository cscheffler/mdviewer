import Foundation
import Testing
import WebKit
@testable import AppCore

@Suite("Scroll interpolation (§7.2)")
struct ScrollInterpolationTests {
    /// A plausible map: blocks of differing heights, lines not contiguous.
    private let map = [
        Anchor(line: 1, top: 0, height: 40),
        Anchor(line: 5, top: 40, height: 200),
        Anchor(line: 9, top: 240, height: 30),
        Anchor(line: 20, top: 270, height: 60),
    ]

    @Test("An empty map yields nothing rather than crashing")
    func empty() {
        #expect(ScrollInterpolation.offset(forLine: 3, in: []) == nil)
        #expect(ScrollInterpolation.line(atOffset: 100, in: []) == nil)
    }

    @Test("A single anchor pins both directions to it")
    func singleAnchor() {
        let one = [Anchor(line: 7, top: 120, height: 40)]
        #expect(ScrollInterpolation.offset(forLine: 999, in: one) == 120)
        #expect(ScrollInterpolation.line(atOffset: -50, in: one) == 7)
    }

    @Test("Positions outside the map clamp to its ends")
    func clamping() {
        #expect(ScrollInterpolation.offset(forLine: -5, in: map) == 0)
        #expect(ScrollInterpolation.offset(forLine: 999, in: map) == 270)
        #expect(ScrollInterpolation.line(atOffset: -100, in: map) == 1)
        #expect(ScrollInterpolation.line(atOffset: 10_000, in: map) == 20)
    }

    @Test("Exact anchors map to their own offsets")
    func exactAnchors() {
        for anchor in map {
            #expect(ScrollInterpolation.offset(forLine: Double(anchor.line), in: map) == anchor.top)
            #expect(ScrollInterpolation.line(atOffset: anchor.top, in: map) == Double(anchor.line))
        }
    }

    @Test("Between anchors it interpolates rather than snapping")
    func interpolates() {
        // Halfway from line 5 to line 9 is halfway from 40 to 240.
        #expect(ScrollInterpolation.offset(forLine: 7, in: map) == 140)
        #expect(ScrollInterpolation.line(atOffset: 140, in: map) == 7)
    }

    /// The done-when: "both directions track smoothly and cannot drift apart".
    /// Round-tripping is what would accumulate drift if the two directions
    /// disagreed even slightly.
    @Test("A round trip returns where it started, repeatedly")
    func roundTripIsStable() {
        for start in stride(from: 0.0, through: 270.0, by: 3.0) {
            guard let line = ScrollInterpolation.line(atOffset: start, in: map),
                  let back = ScrollInterpolation.offset(forLine: line, in: map)
            else { Issue.record("no mapping at \(start)"); continue }
            #expect(abs(back - start) < 0.0001, "offset \(start) came back as \(back)")
        }

        // And iterating the round trip must not walk away.
        var offset = 137.0
        for _ in 0..<50 {
            guard let line = ScrollInterpolation.line(atOffset: offset, in: map),
                  let next = ScrollInterpolation.offset(forLine: line, in: map) else { break }
            offset = next
        }
        #expect(abs(offset - 137.0) < 0.0001, "drifted to \(offset) after 50 round trips")
    }

    @Test("A zero-height span does not divide by zero")
    func degenerateSpans() {
        let flat = [Anchor(line: 1, top: 50, height: 0), Anchor(line: 4, top: 50, height: 0)]
        #expect(ScrollInterpolation.line(atOffset: 50, in: flat) == 1)
        #expect(ScrollInterpolation.offset(forLine: 2, in: flat) != nil)
    }
}

@MainActor
@Suite("Driver and follower (§7.3)")
struct ScrollSynchroniserTests {
    @Test("The first pane to move becomes the driver")
    func firstMoverDrives() {
        let sync = ScrollSynchroniser()
        let now = Date()
        #expect(sync.shouldDrive(.editor, now: now))
        #expect(!sync.shouldDrive(.preview, now: now.addingTimeInterval(0.01)))
    }

    /// Without this the follower's programmatic scroll looks like input to the
    /// driver, and the two walk apart.
    @Test("The driver keeps the wheel while it is still moving")
    func driverKeepsTheWheel() {
        let sync = ScrollSynchroniser()
        var now = Date()
        #expect(sync.shouldDrive(.editor, now: now))
        for _ in 0..<20 {
            now = now.addingTimeInterval(0.1)          // shorter than the idle gap
            #expect(sync.shouldDrive(.editor, now: now))
            #expect(!sync.shouldDrive(.preview, now: now))
        }
    }

    @Test("The wheel passes over after an idle gap")
    func idleReleases() {
        let sync = ScrollSynchroniser()
        let now = Date()
        #expect(sync.shouldDrive(.editor, now: now))
        #expect(!sync.shouldDrive(.preview, now: now.addingTimeInterval(0.2)))
        #expect(sync.shouldDrive(.preview, now: now.addingTimeInterval(0.26)))
    }

    @Test("Disabled means neither pane drives")
    func disabled() {
        let sync = ScrollSynchroniser()
        sync.isEnabled = false
        #expect(!sync.shouldDrive(.editor))
        #expect(!sync.shouldDrive(.preview))
    }

    @Test("Reset hands the wheel to whoever moves next")
    func reset() {
        let sync = ScrollSynchroniser()
        let now = Date()
        #expect(sync.shouldDrive(.editor, now: now))
        sync.reset()
        #expect(sync.shouldDrive(.preview, now: now))
    }
}

/// The preview interpolates in JavaScript (§7.2), so the two implementations
/// must agree — otherwise each direction lands somewhere slightly different and
/// the panes drift exactly as §7.3 warns.
@MainActor
@Suite("Preview-side sync (§7.1, §7.2)")
struct PreviewScrollSyncTests {
    private static nonisolated(unsafe) var handlers: [PreviewSchemeHandler] = []

    private func page(_ source: String) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 400),
                                configuration: configuration)
        webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
        for _ in 0..<300 {
            if webView.isLoading == false,
               let ready = try? await webView.evaluateJavaScript("typeof window.mdv"),
               ready as? String == "object" { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let blocks = MarkdownPipeline.render(source).blocks
        var html: [String: String] = [:]
        for block in blocks { html[block.key] = block.html }
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);",
            arguments: ["payload": ["keys": blocks.map(\.key), "lines": blocks.map(\.line),
                                    "html": html, "footnoteMode": "endOfDocument"] as [String: Any]],
            contentWorld: .page
        )
        try await Task.sleep(for: .milliseconds(120))
        return webView
    }

    private static let document = (1...60)
        .map { "## Section \($0)\n\nParagraph \($0) with enough words to occupy a line or two.\n\n" }
        .joined()

    @Test("The page reports an anchor map")
    func anchorsExist() async throws {
        let webView = try await page(Self.document)
        let count = try await webView.evaluateJavaScript("window.mdv.anchorCount()") as? Int
        #expect((count ?? 0) > 10, "anchors: \(count ?? -1)")
    }

    @Test("Scrolling to a line and reading it back returns the same line")
    func roundTripInThePage() async throws {
        let webView = try await page(Self.document)
        for target in [10.0, 50.0, 120.0, 200.0] {
            _ = try await webView.evaluateJavaScript("window.mdv.scrollToLine(\(target))")
            try await Task.sleep(for: .milliseconds(40))
            let back = try await webView.evaluateJavaScript("window.mdv.lineAtTop()") as? Double
            #expect(back != nil)
            #expect(abs((back ?? 0) - target) < 1.5, "asked \(target), got \(back ?? -1)")
        }
    }

    /// The two implementations of §7.2 must not disagree.
    @Test("The page's interpolation matches Swift's on the same anchors")
    func implementationsAgree() async throws {
        let webView = try await page(Self.document)
        let raw = try await webView.evaluateJavaScript(
            "JSON.stringify(window.mdv.anchorsForTest())"
        ) as? String
        guard let raw, let data = raw.data(using: .utf8),
              let anchors = try? JSONDecoder().decode([Anchor].self, from: data), anchors.count > 5
        else { Issue.record("could not read the anchor map"); return }

        for line in stride(from: Double(anchors.first!.line), to: Double(anchors.last!.line), by: 7.0) {
            let js = try await webView.evaluateJavaScript(
                "window.mdv.offsetForLineForTest(\(line))"
            ) as? Double
            let swift = ScrollInterpolation.offset(forLine: line, in: anchors)
            #expect(js != nil && swift != nil)
            #expect(abs((js ?? 0) - (swift ?? 0)) < 0.5,
                    "line \(line): js \(js ?? -1) vs swift \(swift ?? -1)")
        }
    }
}

/// The pieces above are each correct in isolation; this exercises the path
/// between them — scroll observer, driver check, and the tab mediator the two
/// panes talk through.
@MainActor
@Suite("Sync wiring end to end")
struct ScrollSyncWiringTests {
    private func longDocument() -> Document {
        Document(file: TextFile(text: (1...400).map { "Paragraph \($0).\n\n" }.joined()))
    }

    private func laidOutEditor(_ document: Document) -> Editor {
        let editor = Editor(document: document)
        editor.scrollView.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        editor.scrollView.layoutSubtreeIfNeeded()
        editor.textView.layoutSubtreeIfNeeded()
        return editor
    }

    @Test("Scrolling the editor asks the preview to follow")
    func editorDrivesPreview() async throws {
        let tab = TabModel(document: longDocument())
        let editor = laidOutEditor(tab.document)
        let coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)

        var asked: [Double] = []
        tab.movePreview = { asked.append($0) }

        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 800))
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        try await Task.sleep(for: .milliseconds(60))

        #expect(!asked.isEmpty, "the preview was never asked to move")
        #expect((asked.last ?? 0) > 0, "reported line \(asked.last ?? -1)")
    }

    /// §7.3: while one pane is driving, the other's scrolls must not answer
    /// back — that feedback is what makes the two walk apart.
    @Test("The follower's scrolls are ignored while the driver is moving")
    func followerDoesNotAnswerBack() async throws {
        let tab = TabModel(document: longDocument())
        let editor = laidOutEditor(tab.document)
        let coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)

        var editorAsks = 0
        tab.movePreview = { _ in editorAsks += 1 }

        // The preview takes the wheel first, as if the reader scrolled it.
        #expect(tab.sync.shouldDrive(.preview))

        // Now the editor moves — as the follower, because the preview moved it.
        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 500))
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        try await Task.sleep(for: .milliseconds(60))

        #expect(editorAsks == 0, "the follower reported back \(editorAsks) times")
    }

    @Test("Being moved by line lands the editor near that line")
    func editorFollowsALine() async throws {
        let tab = TabModel(document: longDocument())
        let editor = laidOutEditor(tab.document)
        let coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)

        tab.moveEditor?(120)
        // Long enough for the settle passes: TextKit replaces its estimated
        // geometry shortly after the scroll, moving the content under a fixed
        // offset (§7.1).
        try await Task.sleep(for: .milliseconds(300))

        let reported = editor.sourceLineAtTop
        #expect(reported != nil)
        #expect(abs((reported ?? 0) - 120) < 4, "asked for line 120, sits at \(reported ?? -1)")
    }
}
