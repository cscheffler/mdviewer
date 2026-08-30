import Foundation

/// Decides which pane is allowed to move the other (§7.3).
///
/// Without this the panes drive each other: each one's programmatic scroll
/// looks like user input to the other, floating-point rounding means the value
/// that comes back is never quite the value sent, and the two walk apart.
///
/// The rule is a driver held on direct input and released after an idle gap.
/// `now` is injected so §13 can test the timing without sleeping.
@MainActor
public final class ScrollSynchroniser {
    public enum Pane: Equatable, Sendable { case editor, preview }

    /// How long a pane keeps the wheel after its last input.
    static let idle: TimeInterval = 0.25

    public var isEnabled = true

    private var driver: Pane?
    private var lastInput = Date.distantPast

    public init() {}

    /// True when `pane` may move the other one right now.
    public func shouldDrive(_ pane: Pane, now: Date = Date()) -> Bool {
        guard isEnabled else { return false }
        if driver == pane {
            lastInput = now
            return true
        }
        // The other pane keeps the wheel until it has been quiet for `idle`.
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
