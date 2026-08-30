import Foundation

/// What one pane asks the other to do (§7.2).
public enum ScrollTarget: Equatable, Sendable {
    /// Put this fractional source line at the top of the viewport.
    case line(Double)
    /// Go to the bottom. Sync aligns *tops*, so the pane that needs fewer
    /// pixels per line runs out of document first and its last sections are
    /// unreachable from the other pane — measured at four whole sections. When
    /// the driver is at its own scroll limit the follower goes to its limit
    /// too, and the two documents end together.
    case end
}

/// Decides which pane is allowed to move the other (§7.3).
///
/// Without this the panes drive each other: each one's programmatic scroll
/// looks like user input to the other, floating-point rounding means the value
/// that comes back is never quite the value sent, and the two walk apart.
///
/// Both panes can already tell their own programmatic scrolls from the
/// reader's — `Editor.isProgrammaticallyScrolling` and the page's `programmatic`
/// counter — and that flag, not a clock, is what §7.3's guard actually needs.
/// So **genuine input takes the wheel immediately**, and the idle timer is kept
/// only as a backstop for the events those flags cannot classify. Refusing real
/// input inside the window instead dropped the gesture outright: the panes
/// stayed wherever the refusal left them, with nothing to reconcile them, and
/// trackpad momentum holds the wheel far longer than the window anyway.
///
/// `now` is injected so §13 can test the timing without sleeping.
@MainActor
public final class ScrollSynchroniser {
    public enum Pane: Equatable, Sendable { case editor, preview }

    /// How long a pane keeps the wheel against *unclassified* motion.
    static let idle: TimeInterval = 0.25

    public var isEnabled = true

    private var driver: Pane?
    private var lastInput = Date.distantPast

    public init() {}

    /// True when `pane` may move the other one right now.
    ///
    /// `userInitiated` is the pane's own verdict on the event: the reader's
    /// finger on this pane, rather than a scroll that arrived some other way.
    public func shouldDrive(_ pane: Pane, userInitiated: Bool = false,
                            now: Date = Date()) -> Bool {
        guard isEnabled else { return false }
        if userInitiated || driver == pane {
            driver = pane
            lastInput = now
            return true
        }
        // Nothing classified this one, so fall back to the clock: the other
        // pane keeps the wheel until it has been quiet for `idle`.
        guard now.timeIntervalSince(lastInput) >= Self.idle else { return false }
        driver = pane
        lastInput = now
        return true
    }

    /// Forgets the current driver — used when the document changes underneath,
    /// where neither pane's position means anything yet.
    public func reset() {
        driver = nil
        lastInput = .distantPast
    }
}
