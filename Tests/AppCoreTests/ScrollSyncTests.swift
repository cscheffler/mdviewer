import Foundation
import Testing
import WebKit
@testable import AppCore

@Suite("Scroll interpolation (§7.2)")
struct ScrollMapTests {
    /// A plausible map: blocks of differing heights and differing extents,
    /// lines not contiguous. Block 5–8 is a four-line block 200 px tall; block
    /// 20 is a one-line paragraph 60 px tall.
    private let map = ScrollMap([
        Anchor(line: 1, end: 1, top: 0, height: 40),
        Anchor(line: 5, end: 8, top: 60, height: 200),
        Anchor(line: 12, end: 12, top: 280, height: 30),
        Anchor(line: 20, end: 20, top: 330, height: 60),
    ])

    @Test("An empty map yields nothing rather than crashing")
    func empty() {
        let none = ScrollMap([])
        #expect(none.isEmpty)
        #expect(none.offset(forLine: 3) == nil)
        #expect(none.line(atOffset: 100) == nil)
    }

    /// The old map had nothing past a lone anchor's top, so a document of one
    /// block pinned the editor at line 1 for ever.
    @Test("A single anchor still spans its own extent")
    func singleAnchor() {
        let one = ScrollMap([Anchor(line: 7, end: 7, top: 120, height: 40)])
        #expect(one.offset(forLine: 7) == 120)
        #expect(one.offset(forLine: 7.5) == 140)
        #expect(one.offset(forLine: 8) == 160)
        #expect(one.offset(forLine: 999) == 160)
        #expect(one.line(atOffset: -50) == 7)
        #expect(one.line(atOffset: 140) == 7.5)
    }

    @Test("Positions outside the map clamp to its ends")
    func clamping() {
        #expect(map.offset(forLine: -5) == 0)
        #expect(map.offset(forLine: 999) == 390)     // 330 + the last block's 60
        #expect(map.line(atOffset: -100) == 1)
        #expect(map.line(atOffset: 10_000) == 21)
    }

    @Test("Exact anchors map to their own offsets")
    func exactAnchors() {
        for anchor in [(1.0, 0.0), (5.0, 60.0), (12.0, 280.0), (20.0, 330.0)] {
            #expect(map.offset(forLine: anchor.0) == anchor.1)
            #expect(map.line(atOffset: anchor.1) == anchor.0)
        }
    }

    /// The defect this replaced: `height` was collected and never read, so the
    /// fraction inside a block was scaled by the line-number gap to the *next*
    /// anchor. A paragraph written on one source line — the normal style for
    /// anyone who does not hard-wrap — mapped its whole rendered height into a
    /// fraction of one line gap, and the follower stalled and then lurched.
    @Test("Inside a block the fraction scales by the block's own height")
    func fractionUsesTheBlockExtent() {
        // Line 12 is one source line, 30 px tall, and the next anchor is eight
        // lines later. Half a line in is half the *block*, not a sixteenth of
        // the gap.
        #expect(map.offset(forLine: 12.5) == 295)
        #expect(map.line(atOffset: 295) == 12.5)

        // And the gap between blocks is travelled by the blank lines: line 12
        // ends at 310, line 20 starts at 330, and line 13 is already past the
        // block.
        #expect(map.offset(forLine: 13) == 310)
        #expect(map.offset(forLine: 16.5) == 320)
    }

    /// A four-line block spreads its lines over its own extent, rather than
    /// putting all four at its top and jumping at the fifth.
    @Test("A multi-line block spreads its lines over its own extent")
    func multiLineBlock() {
        // Lines 5…9 (the first line past the block) over 60…260.
        #expect(map.offset(forLine: 5) == 60)
        #expect(map.offset(forLine: 6) == 110)
        #expect(map.offset(forLine: 7) == 160)
        #expect(map.offset(forLine: 9) == 260)
    }

    /// Everything past the last anchor's top used to be unmapped: a document
    /// ending in a 400-line fence reported the fence's first line for any
    /// position inside it, in both directions.
    @Test("The last block interpolates like any other")
    func terminalAnchor() {
        let fence = ScrollMap([
            Anchor(line: 1, end: 3, top: 0, height: 60),
            Anchor(line: 5, end: 405, top: 80, height: 4000),
        ])
        #expect(fence.line(atOffset: 80) == 5)
        // Halfway down the fence is halfway through its 401 source lines.
        #expect(fence.line(atOffset: 2080) == 205.5)
        #expect(fence.line(atOffset: 4080) == 406)
        #expect(fence.offset(forLine: 205.5) == 2080)
    }

    /// The done-when: "both directions track smoothly and cannot drift apart".
    /// Round-tripping is what would accumulate drift if the two directions
    /// disagreed even slightly.
    @Test("A round trip returns where it started, repeatedly")
    func roundTripIsStable() {
        for start in stride(from: 0.0, through: 390.0, by: 3.0) {
            guard let line = map.line(atOffset: start),
                  let back = map.offset(forLine: line)
            else { Issue.record("no mapping at \(start)"); continue }
            #expect(abs(back - start) < 0.0001, "offset \(start) came back as \(back)")
        }

        // And iterating the round trip must not walk away.
        var offset = 137.0
        for _ in 0..<50 {
            guard let line = map.line(atOffset: offset),
                  let next = map.offset(forLine: line) else { break }
            offset = next
        }
        #expect(abs(offset - 137.0) < 0.0001, "drifted to \(offset) after 50 round trips")
    }

    @Test("A zero-height span does not divide by zero")
    func degenerateSpans() {
        let flat = ScrollMap([Anchor(line: 1, end: 1, top: 50, height: 0),
                              Anchor(line: 4, end: 4, top: 50, height: 0)])
        #expect(flat.line(atOffset: 50) == 1)
        #expect(flat.offset(forLine: 2) != nil)
    }

    /// The collector walks nested blocks too (§7.1), so a list's closing knot
    /// arrives after every one of its items', and a block inside a collapsed
    /// callout is `display: none` — its box is all zeros, so it claims to sit
    /// at the top of the document. Left unfiltered the map runs backwards, and
    /// a binary search over a non-monotone array returns nonsense.
    @Test("Nested and hidden blocks still yield a monotone map")
    func nestedBlocks() {
        let nested = ScrollMap([
            Anchor(line: 2, end: 10, top: 0, height: 300),     // the list
            Anchor(line: 3, end: 4, top: 20, height: 40),      // its items
            Anchor(line: 5, end: 6, top: 80, height: 40),
            Anchor(line: 7, end: 8, top: 140, height: 40),
            Anchor(line: 9, end: 9, top: 0, height: 0),        // a collapsed callout
            Anchor(line: 12, end: 12, top: 320, height: 30),
        ])
        var previous = -1.0
        for line in stride(from: 2.0, through: 14.0, by: 0.25) {
            guard let offset = nested.offset(forLine: line) else {
                Issue.record("no offset for line \(line)"); continue
            }
            #expect(offset >= previous, "line \(line) went backwards to \(offset)")
            previous = offset
        }
        var previousLine = -1.0
        for offset in stride(from: 0.0, through: 360.0, by: 5.0) {
            guard let line = nested.line(atOffset: offset) else {
                Issue.record("no line at offset \(offset)"); continue
            }
            #expect(line >= previousLine, "offset \(offset) went backwards to line \(line)")
            previousLine = line
        }
        // The items are still visible in the map rather than swallowed by the
        // list's own span.
        #expect(nested.offset(forLine: 5) == 80)
        #expect(nested.offset(forLine: 7) == 140)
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

    /// The defect: a gesture refused inside the 250 ms window was dropped and
    /// never reconciled, so the panes stayed wherever the refusal left them —
    /// and trackpad momentum holds the wheel far longer than the window. Both
    /// panes can already tell their own scrolls from the reader's, which is
    /// what §7.3's guard actually needs.
    @Test("The reader's own input takes the wheel at once")
    func userInputWinsImmediately() {
        let sync = ScrollSynchroniser()
        let now = Date()
        #expect(sync.shouldDrive(.editor, userInitiated: true, now: now))
        #expect(sync.shouldDrive(.preview, userInitiated: true,
                                 now: now.addingTimeInterval(0.01)))
        // …and the pane that just took it keeps it against unclassified motion.
        #expect(!sync.shouldDrive(.editor, now: now.addingTimeInterval(0.02)))
    }

    /// The timer survives as the backstop for events neither flag can classify.
    @Test("Unclassified motion still waits out the idle gap")
    func unclassifiedMotionWaits() {
        let sync = ScrollSynchroniser()
        let now = Date()
        #expect(sync.shouldDrive(.preview, userInitiated: true, now: now))
        #expect(!sync.shouldDrive(.editor, now: now.addingTimeInterval(0.1)))
        #expect(sync.shouldDrive(.editor, now: now.addingTimeInterval(0.4)))
    }

    @Test("Disabled means neither pane drives")
    func disabled() {
        let sync = ScrollSynchroniser()
        sync.isEnabled = false
        #expect(!sync.shouldDrive(.editor))
        #expect(!sync.shouldDrive(.preview, userInitiated: true))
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

/// Records what the page posts over the `sync` handler, so §13 can assert on
/// the messages the app itself would receive rather than on a spy the page
/// installed for the occasion.
@MainActor
final class SyncRecorder: NSObject, WKScriptMessageHandler {
    private(set) var reports: [[String: Any]] = []

    func clear() { reports = [] }

    /// Waits for a report rather than sleeping a fixed time for one.
    ///
    /// A `scroll` event crosses the JS bridge and comes back on the main
    /// queue; under `swift test`'s parallelism that took longer than the 300 ms
    /// this used to sleep, and `endAlignment` failed on three full runs in
    /// eight while passing eight times out of eight on its own. A poll makes
    /// the wait as long as it has to be and no longer; the assertions that
    /// follow are unchanged, and a report that never arrives still fails them.
    @MainActor
    func waitForReport(timeout: Duration = .seconds(3)) async {
        let deadline = ContinuousClock.now + timeout
        while reports.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    nonisolated func userContentController(
        _ controller: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        MainActor.assumeIsolated {
            guard let report = message.body as? [String: Any] else { return }
            reports.append(report)
        }
    }
}

/// The preview interpolates in JavaScript (§7.2), so the two implementations
/// must agree — otherwise each direction lands somewhere slightly different and
/// the panes drift exactly as §7.3 warns.
@MainActor
@Suite("Preview-side sync (§7.1, §7.2)")
struct PreviewScrollSyncTests {
    private static nonisolated(unsafe) var handlers: [PreviewSchemeHandler] = []

    private func page(
        _ source: String, recorder: SyncRecorder? = nil
    ) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        if let recorder { configuration.userContentController.add(recorder, name: "sync") }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 400),
                                configuration: configuration)
        webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
        for _ in 0..<300 {
            if webView.isLoading == false,
               let ready = try? await webView.evaluateJavaScript("typeof window.mdv"),
               ready as? String == "object" { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        try await apply(source, to: webView)
        try await Task.sleep(for: .milliseconds(120))
        return webView
    }

    @discardableResult
    private func apply(_ source: String, to webView: WKWebView) async throws -> Any? {
        let blocks = MarkdownPipeline.render(source).blocks
        var html: [String: String] = [:]
        for block in blocks { html[block.key] = block.html }
        return try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);",
            arguments: ["payload": ["keys": blocks.map(\.key), "lines": blocks.map(\.line),
                                    "html": html, "footnoteMode": "endOfDocument"] as [String: Any]],
            contentWorld: .page
        )
    }

    /// Uneven on purpose: one-line paragraphs, whose whole rendered height is
    /// one line of travel, next to fenced code and tables, which are one block
    /// spanning twenty source lines. A document of nothing but one-line blocks
    /// cannot tell a map that reads `data-src-end` from one that ignores it.
    private static let document: String = {
        var text = ""
        for section in 1...20 {
            text += "## Section \(section)\n\n"
            text += "Paragraph \(section) with enough words to occupy a line or two.\n\n"
            if section % 4 == 0 {
                text += "```swift\n"
                text += (1...20).map { "let value\($0) = \(section) * \($0)\n" }.joined()
                text += "```\n\n"
            }
            if section % 6 == 0 {
                text += "| column | value |\n| --- | --- |\n"
                text += (1...12).map { "| row \($0) | \(section) |\n" }.joined()
                text += "\n"
            }
        }
        return text
    }()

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

    /// The two implementations of §7.2 must not disagree — and this is worth
    /// something only because `ScrollMap` is the map the *editor* pane runs on
    /// (§7.1, editor side), not a spare copy kept for the test.
    @Test("The page's interpolation matches the shipped Swift map, both ways")
    func implementationsAgree() async throws {
        let webView = try await page(Self.document)
        let raw = try await webView.evaluateJavaScript(
            "JSON.stringify(window.mdv.anchorsForTest())"
        ) as? String
        guard let raw, let data = raw.data(using: .utf8),
              let anchors = try? JSONDecoder().decode([Anchor].self, from: data), anchors.count > 5
        else { Issue.record("could not read the anchor map"); return }

        let map = ScrollMap(anchors)
        for line in stride(from: Double(anchors.first!.line), to: Double(anchors.last!.line), by: 3.5) {
            let js = try await webView.evaluateJavaScript(
                "window.mdv.offsetForLineForTest(\(line))"
            ) as? Double
            let swift = map.offset(forLine: line)
            #expect(js != nil && swift != nil)
            #expect(abs((js ?? 0) - (swift ?? 0)) < 0.5,
                    "line \(line): js \(js ?? -1) vs swift \(swift ?? -1)")
        }

        // The reverse direction is the one the *preview* drives with, and it is
        // the one that broke past the last anchor.
        let last = anchors.map { $0.top + $0.height }.max() ?? 0
        for offset in stride(from: 0.0, through: last, by: last / 25) {
            let js = try await webView.evaluateJavaScript(
                "window.mdv.lineAtOffsetForTest(\(offset))"
            ) as? Double
            let swift = map.line(atOffset: offset)
            #expect(js != nil && swift != nil)
            #expect(abs((js ?? 0) - (swift ?? 0)) < 0.01,
                    "offset \(offset): js \(js ?? -1) vs swift \(swift ?? -1)")
        }
    }

    /// §7.1's map is one pass over every block element — 6 ms on a 10k-line
    /// document — and it used to be rebuilt lazily from inside the scroll
    /// handler. After an invalidation it must already be warm.
    @Test("The map is rebuilt off the scroll path")
    func mapRebuildsOffTheScrollPath() async throws {
        let webView = try await page(Self.document)
        _ = try await webView.evaluateJavaScript(
            "window.mdv.scrollToLine(40); window.dispatchEvent(new Event('resize')); 0"
        )
        try await apply(Self.document + "\nA newly appended paragraph.\n", to: webView)
        try await Task.sleep(for: .milliseconds(200))
        let warm = try await webView.evaluateJavaScript("window.mdv.mapIsWarmForTest()") as? Bool
        #expect(warm == true, "the map was left cold for the next scroll to rebuild")
    }

    /// §7.3: `restore()`'s re-anchoring `scrollBy` fires the scroll listener
    /// with nothing programmatic in flight, so the page became driver and moved
    /// the source pane although nobody touched the preview — measured at about
    /// 300 lines with an edit above the viewport.
    @Test("Re-anchoring across a morph is not reported as the reader scrolling")
    func reAnchoringDoesNotSeizeTheWheel() async throws {
        let recorder = SyncRecorder()
        let webView = try await page(Self.document, recorder: recorder)
        _ = try await webView.evaluateJavaScript("window.mdv.scrollToLine(90)")
        try await Task.sleep(for: .milliseconds(200))
        recorder.clear()

        // An edit *above* the viewport: every block below it moves, and
        // re-anchoring scrolls the page to keep the reader where they were.
        try await apply("## Inserted\n\nA new opening paragraph.\n\n" + Self.document,
                        to: webView)
        try await Task.sleep(for: .milliseconds(250))
        #expect(recorder.reports.isEmpty,
                "the page reported \(recorder.reports.count) scrolls it made itself")
    }

    /// §7.2: at the driver's own limit the follower goes to its limit, or the
    /// pane needing fewer pixels per line runs out of document first and its
    /// last sections are unreachable from the other pane.
    @Test("The page can be driven to its own end, and says so")
    func endAlignment() async throws {
        let recorder = SyncRecorder()
        let webView = try await page(Self.document, recorder: recorder)
        _ = try await webView.evaluateJavaScript("window.mdv.scrollToEnd()")
        // Longer than the page's own 120 ms release: waiting exactly as long as
        // the timer being waited *for* is a coin toss, and when it came up the
        // wrong way `programmatic` was still 1 and every report below was
        // swallowed.
        try await Task.sleep(for: .milliseconds(300))
        let remaining = try await webView.evaluateJavaScript("""
        document.documentElement.scrollHeight - window.innerHeight - window.scrollY
        """) as? Double
        #expect(abs(remaining ?? 999) < 2, "still \(remaining ?? -1) px from the end")

        // And a reader scroll at the bottom reports `atEnd`, which is what the
        // other pane needs in order to go to *its* end.
        //
        // Away and back in two steps, with the page given a chance to deliver a
        // scroll event between them. Done in one turn — `scrollTo(0, 0)`
        // immediately followed by `scrollTo(0, end)` — the two can coalesce into
        // a position that never changed, and then there is no scroll event to
        // report at all: this test failed on two runs in six that way, and the
        // failure looked like the report being wrong rather than absent.
        recorder.clear()
        _ = try await webView.evaluateJavaScript("""
        window.dispatchEvent(new WheelEvent('wheel'));
        window.scrollTo(0, 0);
        0
        """)
        await recorder.waitForReport()
        recorder.clear()
        _ = try await webView.evaluateJavaScript("""
        window.dispatchEvent(new WheelEvent('wheel'));
        window.scrollTo(0, document.documentElement.scrollHeight);
        0
        """)
        await recorder.waitForReport()
        // The bottom can arrive as more than one event; let the last of them land.
        try await Task.sleep(for: .milliseconds(120))
        #expect(recorder.reports.last?["atEnd"] as? Bool == true,
                "reports: \(recorder.reports)")
        #expect(recorder.reports.last?["user"] as? Bool == true)
    }

    /// A tab switch reloads the shell, so the page comes back at the top while
    /// the source pane restores its own position (§7.2).
    @Test("A restore line survives the render that follows a tab switch")
    func restoreLineIsHeld() async throws {
        let webView = try await page(Self.document)
        let blocks = MarkdownPipeline.render(Self.document).blocks
        var html: [String: String] = [:]
        for block in blocks { html[block.key] = block.html }
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);",
            arguments: ["payload": ["keys": blocks.map(\.key), "lines": blocks.map(\.line),
                                    "html": html, "footnoteMode": "endOfDocument",
                                    "restoreLine": 120.0] as [String: Any]],
            contentWorld: .page
        )
        try await Task.sleep(for: .milliseconds(200))
        let back = try await webView.evaluateJavaScript("window.mdv.lineAtTop()") as? Double
        #expect(abs((back ?? 0) - 120) < 1.5, "restored to \(back ?? -1) instead of 120")
    }
}

/// The number crossing the bridge is a *source line*, and the two panes have to
/// mean the same thing by it. Asserting the two numbers agree with each other
/// proves nothing: `sourceLineAtTop` returned a 0-based array index while
/// `data-src-line` is 1-based, and every line was one out, in both directions,
/// stably enough that no round-trip test could see it. So these assert on the
/// text on screen.
@MainActor
@Suite("The line number the panes share (§7.2)")
struct CrossPaneLineTests {
    /// One paragraph per odd source line, each naming itself.
    private static let source = (1...50)
        .map { "Paragraph \($0) is unique and long enough to be worth reading twice.\n\n" }
        .joined()

    private static nonisolated(unsafe) var handlers: [PreviewSchemeHandler] = []

    private func loadedPage() async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 700, height: 400),
                                configuration: configuration)
        webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
        for _ in 0..<300 {
            if webView.isLoading == false,
               let ready = try? await webView.evaluateJavaScript("typeof window.mdv"),
               ready as? String == "object" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let blocks = MarkdownPipeline.render(Self.source).blocks
        var html: [String: String] = [:]
        for block in blocks { html[block.key] = block.html }
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);",
            arguments: ["payload": ["keys": blocks.map(\.key), "lines": blocks.map(\.line),
                                    "html": html, "footnoteMode": "endOfDocument"] as [String: Any]],
            contentWorld: .page
        )
        try await Task.sleep(for: .milliseconds(150))
        return webView
    }

    private func editor(_ document: Document) -> Editor {
        let editor = Editor(document: document)
        editor.scrollView.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        editor.scrollView.layoutSubtreeIfNeeded()
        editor.textView.layoutSubtreeIfNeeded()
        return editor
    }

    /// The text of the source line the editor has at the top of its viewport.
    ///
    /// Straight from geometry to characters, deliberately: deriving it from
    /// `sourceLineAtTop` would use the very convention under test, and an
    /// off-by-one applied consistently on both sides of the helper is
    /// invisible — which is how a 0-versus-1-based line number survived a
    /// round-trip test in the first place.
    private func topLineText(of editor: Editor, in document: Document) -> String {
        let viewY = Double(editor.scrollView.contentView.bounds.origin.y) + 2
        let containerY = viewY - Double(editor.textView.textContainerOrigin.y)
        guard let fragment = editor.layoutManager.textLayoutFragment(
            for: CGPoint(x: 0, y: max(0, containerY))
        ) else { return "" }
        let content = document.contentStorage
        let offset = content.offset(from: content.documentRange.location,
                                    to: fragment.rangeInElement.location)
        let text = document.storage.string as NSString
        guard offset >= 0, offset <= text.length else { return "" }
        return text.substring(with: text.lineRange(for: NSRange(location: offset, length: 0)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The text of the block the page has under the top edge of its viewport.
    private func topBlockText(of webView: WKWebView) async throws -> String {
        let text = try await webView.evaluateJavaScript("""
        (() => {
          const el = document.elementFromPoint(window.innerWidth / 2, 4);
          const block = el && el.closest ? el.closest("[data-src-line]") : null;
          return block ? block.textContent : "";
        })()
        """) as? String
        return (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("A line the editor reports puts the same paragraph on top of the preview")
    func editorLineSelectsThePreviewParagraph() async throws {
        let document = Document(file: TextFile(text: Self.source))
        let editor = editor(document)
        let webView = try await loadedPage()

        for offset in [140.0, 400.0, 900.0] {
            editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: offset))
            editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
            editor.invalidateAnchorCache()
            guard let line = editor.sourceLineAtTop else {
                Issue.record("the editor reported no line at \(offset)"); continue
            }
            let expected = topLineText(of: editor, in: document)
            guard expected.hasPrefix("Paragraph ") else { continue }   // a blank line

            _ = try await webView.evaluateJavaScript("window.mdv.scrollToLine(\(line))")
            try await Task.sleep(for: .milliseconds(80))
            let shown = try await topBlockText(of: webView)
            #expect(shown == expected,
                    "editor line \(line) is \"\(expected)\" but the preview shows \"\(shown)\"")
        }
    }

    @Test("A line the preview reports puts the same paragraph on top of the editor")
    func previewLineSelectsTheEditorParagraph() async throws {
        let document = Document(file: TextFile(text: Self.source))
        let editor = editor(document)
        let webView = try await loadedPage()

        for target in [200.0, 600.0, 1100.0] {
            _ = try await webView.evaluateJavaScript("window.scrollTo(0, \(target))")
            try await Task.sleep(for: .milliseconds(60))
            guard let line = try await webView.evaluateJavaScript("window.mdv.lineAtTop()") as? Double
            else { Issue.record("the page reported no line at \(target)"); continue }
            let expected = try await topBlockText(of: webView)
            guard expected.hasPrefix("Paragraph ") else { continue }

            editor.scroll(to: .line(line))
            await settle { abs((editor.sourceLineAtTop ?? 0) - line) < 0.6 }
            let shown = topLineText(of: editor, in: document)
            #expect(shown == expected,
                    "preview line \(line) is \"\(expected)\" but the editor shows \"\(shown)\"")
        }
    }
}

/// Waits for a settled condition rather than for a fixed delay.
///
/// The held target re-asserts across six 30 ms turns of the main actor (§7.1),
/// and the suites here share it with several web views, so a plain sleep is a
/// race: the same assertions passed alone and failed in the full run.
@MainActor
private func settle(within seconds: Double = 3, until ready: () -> Bool) async {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if ready() { return }
        try? await Task.sleep(for: .milliseconds(20))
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

        var asked: [ScrollTarget] = []
        tab.movePreview = { asked.append($0) }

        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 800))
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        try await Task.sleep(for: .milliseconds(60))

        #expect(!asked.isEmpty, "the preview was never asked to move")
        if case .line(let line) = asked.last { #expect(line > 1, "reported line \(line)") }
        else { Issue.record("expected a line, got \(String(describing: asked.last))") }
    }

    /// §7.3: while one pane is driving, the other's *unclassified* scrolls must
    /// not answer back — that feedback is what makes the two walk apart.
    @Test("The follower's scrolls are ignored while the driver is moving")
    func followerDoesNotAnswerBack() async throws {
        let tab = TabModel(document: longDocument())
        let editor = laidOutEditor(tab.document)
        let coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)

        var editorAsks = 0
        tab.movePreview = { _ in editorAsks += 1 }

        // The preview takes the wheel first, as if the reader scrolled it.
        #expect(tab.sync.shouldDrive(.preview, userInitiated: true))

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

        tab.moveEditor?(.line(120))
        // TextKit replaces its estimated geometry shortly after the scroll,
        // moving the content under a fixed offset, so the target is held across
        // several passes before it settles (§7.1).
        await settle { abs((editor.sourceLineAtTop ?? 0) - 120) < 4 }

        let reported = editor.sourceLineAtTop
        #expect(reported != nil)
        #expect(abs((reported ?? 0) - 120) < 4, "asked for line 120, sits at \(reported ?? -1)")
    }

    /// The defect: `tab.moveEditor` was registered in `makeNSView`, which runs
    /// once. One editor serves every tab, so a switch rebound the view without
    /// re-registering, and preview→editor sync was dead in every tab but the
    /// first — the preview scrolled nearly two screens and the source pane
    /// never moved. A test that calls `connectSync` itself cannot see this.
    @Test("Preview→editor sync survives a rebind to another tab")
    func moverIsRegisteredForEveryTab() async throws {
        let first = TabModel(document: longDocument())
        let editor = laidOutEditor(first.document)
        let coordinator = SourceEditor.Coordinator(tab: first)
        coordinator.connectSync(editor)

        let second = TabModel(document: longDocument())
        let third = TabModel(document: longDocument())
        for tab in [second, third] {
            coordinator.show(tab)                       // what `updateNSView` does
            #expect(tab.moveEditor != nil, "no mover registered for the incoming tab")
            tab.moveEditor?(.line(150))
            await settle { abs((editor.sourceLineAtTop ?? 0) - 150) < 4 }
            let reported = editor.sourceLineAtTop
            #expect(abs((reported ?? 0) - 150) < 4,
                    "asked for line 150, sits at \(reported ?? -1)")
        }
    }

    /// The defect: the editor restored *pixels*, and TextKit 2's height
    /// estimates change while the tab is away, so the same offset meant line
    /// 183.5 going out and 151.1 coming back.
    @Test("A tab switch restores the line, not the pixel offset")
    func tabSwitchRestoresTheLine() async throws {
        let first = TabModel(document: longDocument())
        let second = TabModel(document: longDocument())
        let editor = laidOutEditor(first.document)
        let coordinator = SourceEditor.Coordinator(tab: first)
        coordinator.connectSync(editor)

        editor.scroll(to: .line(180))
        await settle { abs((editor.sourceLineAtTop ?? 0) - 180) < 4 }
        // Long enough for the held target's own passes to finish, so what is
        // being tested is the *restore* and not a re-assert left over from the
        // scroll that got us here (§7.1).
        try await Task.sleep(for: .milliseconds(250))
        let before = editor.sourceLineAtTop ?? 0
        #expect(abs(before - 180) < 4, "did not reach line 180: \(before)")
        #expect(abs(first.syncLine - 180) < 4, "stashed line \(first.syncLine)")

        coordinator.show(second)                        // away…
        await settle { abs((editor.sourceLineAtTop ?? 0) - 1) < 4 }
        #expect(abs((editor.sourceLineAtTop ?? 0) - 1) < 4, "the other tab did not start at its top")

        coordinator.show(first)                         // …and back
        await settle { abs((editor.sourceLineAtTop ?? 0) - before) < 4 }

        let after = editor.sourceLineAtTop ?? 0
        #expect(abs(after - before) < 4,
                "left at line \(before), came back to \(after)")
    }

    /// §7.2: `NSClipView.scroll(to:)` does not constrain the origin, so an
    /// unclamped target strands the last line mid-pane above empty space — a
    /// position the reader cannot produce.
    @Test("The pane is never scrolled past the end of its own document")
    func neverScrollsPastTheEnd() async throws {
        let tab = TabModel(document: longDocument())
        let editor = laidOutEditor(tab.document)
        let limit = Double(editor.textView.frame.height)
                  - Double(editor.scrollView.contentView.bounds.height)

        for line in [700.0, 799.0, 800.0, 5000.0] {
            editor.scroll(to: .line(line))
            // Watched across the whole settle window, because the re-asserts
            // scroll again and each one has to clamp too (§7.1).
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(25))
                let origin = Double(editor.scrollView.contentView.bounds.origin.y)
                #expect(origin <= limit + 1,
                        "line \(line) left the pane at \(origin), max \(limit)")
            }
        }
    }

    /// §7.2: the scroll returned without moving whenever the fragment lookup
    /// failed, which is exactly what happens for a line starting at the very
    /// end of the storage — so the last line of the document could not be
    /// reached from the preview at all.
    @Test("Every line the page can emit as an anchor is reachable")
    func everyLineIsReachable() async throws {
        let text = (1...120).map { "Paragraph \($0).\n\n" }.joined()
        let document = Document(file: TextFile(text: text))
        let editor = laidOutEditor(document)
        let count = document.highlighter.lineCount

        var previous = -1.0
        // Including the terminal anchor the map appends past the last block.
        for line in stride(from: 1.0, through: Double(count + 1), by: 1.0) {
            editor.scroll(to: .line(line))
            try await Task.sleep(for: .milliseconds(4))
            let origin = Double(editor.scrollView.contentView.bounds.origin.y)
            #expect(origin >= previous - 1,
                    "line \(line) moved backwards, to \(origin) from \(previous)")
            previous = origin
        }
        // …and each of the last few, asked for from the top of the document,
        // actually arrives rather than being silently ignored.
        for line in [Double(count - 1), Double(count), Double(count + 1)] {
            editor.scroll(to: .line(1))
            await settle { !editor.isAtEnd }
            #expect(!editor.isAtEnd, "could not get back to the top")
            editor.scroll(to: .line(line))
            await settle { editor.isAtEnd }
            let origin = Double(editor.scrollView.contentView.bounds.origin.y)
            #expect(editor.isAtEnd, "line \(line) left the pane at \(origin)")
        }
    }

    /// The incoming document is shorter, so the clip origin left over from the
    /// outgoing one is past its end and AppKit clamps it — repeatedly, as
    /// TextKit settles the new document's height. Read as the reader scrolling,
    /// each clamp cancelled the restore and drove the incoming tab to the end
    /// of a document nobody had scrolled: reproduced by hand, switching from
    /// the end of a 276-line file put the other tab on its last note.
    @Test("A switch away from the end still restores the other tab")
    func switchingFromTheEndRestoresTheOtherTab() async throws {
        let long = TabModel(document: longDocument())
        let short = TabModel(document: Document(
            file: TextFile(text: (1...40).map { "Note \($0).\n\n" }.joined())
        ))
        short.syncLine = 11
        let editor = laidOutEditor(long.document)
        let coordinator = SourceEditor.Coordinator(tab: long)
        coordinator.connectSync(editor)

        editor.scroll(to: .line(800))
        await settle { editor.isAtEnd }
        try await Task.sleep(for: .milliseconds(250))
        #expect(editor.isAtEnd, "did not reach the end of the outgoing document")

        var asked: [ScrollTarget] = []
        short.movePreview = { asked.append($0) }
        coordinator.show(short)
        await settle { abs((editor.sourceLineAtTop ?? 0) - 11) < 4 }

        let landed = editor.sourceLineAtTop ?? -1
        #expect(abs(landed - 11) < 4, "landed on line \(landed) instead of 11")
        #expect(!asked.contains(.end), "drove the incoming tab's preview to its end")
    }

    /// §7.2: sync aligns tops, so the pane needing fewer pixels per line runs
    /// out of document first — measured at four whole sections unreachable.
    @Test("At its own limit the driver asks the follower for its limit")
    func endDrivesEnd() async throws {
        let tab = TabModel(document: longDocument())
        let editor = laidOutEditor(tab.document)
        let coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)

        var asked: [ScrollTarget] = []
        tab.movePreview = { asked.append($0) }

        editor.scrollView.contentView.scroll(
            to: NSPoint(x: 0, y: editor.textView.frame.height)
        )
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        try await Task.sleep(for: .milliseconds(80))

        #expect(asked.last == .end, "asked for \(String(describing: asked.last))")
    }

    /// §7.3: `holdTarget` re-asserts six times over 180 ms and used to be
    /// cancelled only after `shouldDrive` succeeded. It cannot succeed when the
    /// synchroniser refuses — with sync off (§7.4) it always does — so the
    /// reader scrolled, was dragged straight back, and had no way to win.
    /// Releasing the target is the reader's, whether or not this pane is
    /// allowed to report onward.
    @Test("The reader's scroll cancels a held target even when refused")
    func readerBeatsTheHeldTarget() async throws {
        let tab = TabModel(document: longDocument())
        let editor = laidOutEditor(tab.document)
        let coordinator = SourceEditor.Coordinator(tab: tab)
        coordinator.connectSync(editor)
        tab.movePreview = { _ in }

        // The preview owns the wheel and has just moved the editor.
        #expect(tab.sync.shouldDrive(.preview, userInitiated: true))
        tab.moveEditor?(.line(300))
        try await Task.sleep(for: .milliseconds(40))

        // Sync goes off under their hand — the one case where `shouldDrive`
        // refuses whatever the reader does (§7.4).
        tab.sync.isEnabled = false

        // The reader now scrolls the source pane themselves. `noteUserInput` is
        // what a wheel event does (§7.3): the pane's own verdict on where the
        // motion came from.
        editor.noteUserInput()
        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 40))
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        try await Task.sleep(for: .milliseconds(300))

        let origin = Double(editor.scrollView.contentView.bounds.origin.y)
        #expect(origin < 200, "the held target dragged the reader back to \(origin)")
    }
}
