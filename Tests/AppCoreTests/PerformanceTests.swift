import Foundation
import Testing
@testable import AppCore

/// §12's table, measured. Every case states the spec's own budget, so a
/// regression names the row it broke rather than a bare number.
///
/// Run in release — `make bench`. A debug build carries bounds checks and no
/// inlining, and measuring the wrong configuration would either fail honest
/// code or pass code that is too slow. The suite is tagged so `make test`
/// leaves it alone.
enum Bench {
    /// False in a debug build, where every one of §12's budgets is the wrong
    /// question.
    static var isRelease: Bool {
        #if DEBUG
        false
        #else
        true
        #endif
    }

    /// The best of several runs, in **thread CPU time**.
    ///
    /// A single wall-clock sample on a shared machine measures whatever else
    /// was running, and §12 is a statement about the code. Best-of-N takes most
    /// of that out; the clock takes the rest. Every case here is a synchronous
    /// single-threaded computation — `MarkdownPipeline.render` is one
    /// `nonisolated` function and the highlighter's pass is another — so time
    /// this thread was descheduled for is not work the code did.
    ///
    /// `HighlighterTests` reached the same conclusion first, for the same
    /// reason. It mattered here because the render row has the least headroom
    /// in the table: measured on a quiet machine 128.3 ms of 130, and 131.7 ms
    /// — a failure — on the same code immediately after a release build, with
    /// nothing changed but the load.
    static func best(_ runs: Int = 5, _ body: () -> Void) -> Duration {
        func now() -> Duration {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return .seconds(time.tv_sec) + .nanoseconds(time.tv_nsec)
        }
        var fastest = Duration.seconds(3600)
        for _ in 0..<runs {
            let start = now()
            body()
            let elapsed = now() - start
            if elapsed < fastest { fastest = elapsed }
        }
        return fastest
    }

    static func milliseconds(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    static func report(_ name: String, _ measured: Duration, budget: Duration) {
        // Built by interpolation, not `String(format:)` with `%s`: the C
        // formatter takes a byte pointer and mangled the arrow in every label.
        let padded = name.count < 50 ? name + String(repeating: " ", count: 50 - name.count) : name
        let value = String(format: "%7.1f", milliseconds(measured))
        let limit = String(format: "%.0f", milliseconds(budget))
        FileHandle.standardError.write(Data("  §12  \(padded) \(value) ms  (budget \(limit) ms)\n".utf8))
    }

    /// A document of `lines` lines with the mixture §12's rows assume.
    static func document(lines: Int, maths: Bool = false) -> String {
        var out: [String] = []
        var index = 0
        while out.count < lines {
            index += 1
            out.append("## Section \(index)")
            out.append("")
            out.append("A paragraph of ordinary prose with some **emphasis**, a "
                       + "[link](https://example.com) and `inline code` in it.")
            out.append("")
            if maths, index % 4 == 0 {
                out.append("Inline $a^2 + b^2 = c^2$ and a display block:")
                out.append("")
                out.append("$$")
                out.append("\\int_0^1 x^2 \\, dx = \\frac{1}{3}")
                out.append("$$")
                out.append("")
            }
            if index % 3 == 0 {
                out.append("```swift")
                out.append("let value = compute(\(index))")
                out.append("```")
                out.append("")
            }
            if index % 5 == 0 {
                out.append("- first item")
                out.append("- second item")
                out.append("")
            }
        }
        return out.prefix(lines).joined(separator: "\n")
    }
}

/// Skipped unless the package was built for release. §12's numbers describe
/// optimised code, and a debug build is 4–5× slower — measured: the 10k-line
/// render is 123 ms in release and 630 ms in debug. Asserting release budgets
/// against a debug build fails honest code; loosening them to fit debug would
/// stop the row meaning anything. `make bench` builds release and runs these.
///
/// `.serialized` because `Bench.best` measures wall clock, not thread CPU time:
/// run in parallel, the 1 MB-document case allocates and renders a 1 MB buffer
/// three times while the render case is timing itself, and the render row —
/// the only one without generous headroom — paid a systematic 4% for it and
/// failed outright at 132.5 ms against its 130 ms budget. `HighlighterTests`
/// solves the same hazard the other way, with `CLOCK_THREAD_CPUTIME_ID`; here
/// the work is what has to be measured end to end, so the cases take turns.
@Suite("§12 performance targets", .tags(.performance), .serialized,
       .enabled(if: Bench.isRelease))
struct PerformanceTests {
    /// Keystroke → source highlight, visible range, 10k lines: < 16 ms.
    @MainActor
    @Test("Keystroke to source highlight, 10k lines")
    func keystrokeHighlight() {
        let document = Document(file: TextFile(text: Bench.document(lines: 10_000)))
        let storage = document.storage
        let highlighter = document.highlighter
        // The visible range is what §5.2 paints synchronously; the rest settles.
        let visible = NSRange(location: 0, length: min(4_000, storage.length))
        highlighter.rebuild(storage, visible: visible)

        let measured = Bench.best {
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: 100, length: 0), with: "x")
            storage.endEditing()
            highlighter.edited(storage, range: NSRange(location: 100, length: 1),
                               changeInLength: 1, visible: visible)
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: 100, length: 1), with: "")
            storage.endEditing()
            highlighter.edited(storage, range: NSRange(location: 100, length: 0),
                               changeInLength: -1, visible: visible)
        }
        Bench.report("keystroke → source highlight (10k lines)", measured,
                     budget: .milliseconds(16))
        #expect(measured < .milliseconds(16))
    }

    /// Typography marks recomputed, 10k lines: within the keystroke budget.
    @MainActor
    @Test("Typography marks stay inside the keystroke budget")
    func typographyMarks() {
        let document = Document(file: TextFile(text: Bench.document(lines: 10_000)))
        let storage = document.storage
        let highlighter = document.highlighter
        highlighter.typographyRules = TypographyRules()
        let visible = NSRange(location: 0, length: min(4_000, storage.length))
        highlighter.rebuild(storage, visible: visible)

        // The same edit cycle as the keystroke row, so the two are comparable.
        // A no-op `edited` call measured 0.1 ms and pinned nothing: §5.2 short-
        // circuits when nothing changed, so the marks were never recomputed.
        func cycle() {
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: 100, length: 0), with: "x")
            storage.endEditing()
            highlighter.edited(storage, range: NSRange(location: 100, length: 1),
                               changeInLength: 1, visible: visible)
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: 100, length: 1), with: "")
            storage.endEditing()
            highlighter.edited(storage, range: NSRange(location: 100, length: 0),
                               changeInLength: -1, visible: visible)
        }
        let measured = Bench.best { cycle() }
        Bench.report("typography marks recomputed (10k lines)", measured,
                     budget: .milliseconds(16))
        #expect(measured < .milliseconds(16))

        // …and what the marks themselves cost, which is the number §12's row
        // is actually about.
        highlighter.typographyRules = nil
        highlighter.invalidate()
        highlighter.rebuild(storage, visible: visible)
        let without = Bench.best { cycle() }
        Bench.report("  of which the marks add", measured - without, budget: .milliseconds(16))
    }

    /// Keystroke → preview updated, 10k lines with maths: < 250 ms. The render
    /// itself is the part §12 budgets here; the 120 ms debounce is wall clock.
    @Test("Render a 10k-line document with maths")
    func renderWithMaths() {
        let text = Bench.document(lines: 10_000, maths: true)
        // The default five runs rather than three: this is the tightest row in
        // §12, and on the machine it was reviewed on best-of-3 landed at
        // 124.7–129.4 ms of 130 while best-of-5 sits at 125.7–127.0. A truer
        // minimum is worth another 0.25 s of suite time on the one row where
        // the difference is the difference between passing and not.
        let measured = Bench.best { _ = MarkdownPipeline.render(text) }
        Bench.report("render (10k lines with maths)", measured, budget: .milliseconds(130))
        // 250 ms total, of which 120 ms is the debounce §4.2 spends waiting.
        #expect(measured < .milliseconds(130))
    }

    /// Open a 1 MB document: < 1 s to first paint. The parse and the first
    /// highlight are what stand between the file and pixels.
    @MainActor
    @Test("Open a 1 MB document")
    func openLargeDocument() {
        var text = Bench.document(lines: 20_000)
        while text.utf8.count < 1_000_000 { text += "\n" + Bench.document(lines: 2_000) }

        let measured = Bench.best(3) {
            let document = Document(file: TextFile(text: text))
            document.highlighter.rebuild(document.storage,
                                         visible: NSRange(location: 0, length: 4_000))
            _ = MarkdownPipeline.render(document.text)
        }
        Bench.report("open 1 MB document to first paint", measured, budget: .seconds(1))
        #expect(measured < .seconds(1))
    }

    /// Settings change → preview restyled: < 50 ms. This is the whole CSS
    /// mapping; the page's own restyle is a property write.
    @MainActor
    @Test("Resolve the settings to CSS")
    func settingsToCSS() {
        let settings = SettingsStore()
        let measured = Bench.best { _ = settings.previewStyle(for: nil) }
        Bench.report("settings → CSS custom properties", measured, budget: .milliseconds(50))
        #expect(measured < .milliseconds(50))
    }

    /// The typography command over a large document. §12 has no row for it,
    /// but M8's review measured 1.6 s on 28k lines and called it out, so it is
    /// pinned here rather than left to be rediscovered.
    @Test("Fix Typography over a 10k-line document")
    func typographyCommand() {
        let text = Bench.document(lines: 10_000)
        let measured = Bench.best(3) { _ = TypographyEngine.substitutions(in: text) }
        Bench.report("typography substitutions (10k lines)", measured, budget: .milliseconds(500))
        #expect(measured < .milliseconds(500))
    }
}

extension Tag {
    @Tag static var performance: Self
}
