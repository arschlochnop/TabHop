import Foundation

/// Tracks runtime health of the private WindowServer bridge.
/// Distinguishes permanent symbol unavailability from transient WindowServer hiccups
/// (e.g. sleep/wake or display hotplug), and supports automatic recovery when calls succeed again.
public struct FullModeHealthTracker: Equatable, Sendable {
    public let hasRequiredSymbols: Bool
    public let failureThreshold: Int
    public private(set) var consecutiveFailures: Int = 0
    public private(set) var isDegraded: Bool

    public init(hasRequiredSymbols: Bool, failureThreshold: Int = 5) {
        self.hasRequiredSymbols = hasRequiredSymbols
        self.failureThreshold = max(1, failureThreshold)
        self.isDegraded = !hasRequiredSymbols
    }

    public var isFullModeActive: Bool {
        hasRequiredSymbols && !isDegraded
    }

    /// Records a successful private bridge call. Automatically recovers from runtime degradation.
    /// Returns `true` if `isFullModeActive` transitioned from `false` to `true`.
    @discardableResult
    public mutating func recordSuccess() -> Bool {
        guard hasRequiredSymbols else { return false }
        consecutiveFailures = 0
        if isDegraded {
            isDegraded = false
            return true
        }
        return false
    }

    /// Records a failed private bridge call. Only transitions to degraded after reaching
    /// `failureThreshold` consecutive failures so transient sleep/display glitches never stick.
    /// Returns `true` if `isFullModeActive` transitioned from `true` to `false`.
    @discardableResult
    public mutating func recordFailure() -> Bool {
        guard hasRequiredSymbols else { return false }
        consecutiveFailures += 1
        if !isDegraded && consecutiveFailures >= failureThreshold {
            isDegraded = true
            return true
        }
        return false
    }
}

/// Coalesces overlapping asynchronous reconciliation requests so at most one pass is running
/// and at most one follow-up pass is queued, preventing backlog under rapid ⌥Tab or Space switches.
public struct ReconcileCoalescer: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case running
        case runningWithPendingFollowUp
    }

    public private(set) var state: State = .idle

    public init() {}

    /// Call before dispatching work onto a background queue.
    /// Returns `true` only when the caller should actually dispatch a new pass.
    public mutating func requestStart() -> Bool {
        switch state {
        case .idle:
            state = .running
            return true
        case .running:
            state = .runningWithPendingFollowUp
            return false
        case .runningWithPendingFollowUp:
            return false
        }
    }

    /// Call when a reconciliation pass completes.
    /// Returns `true` if a coalesced follow-up pass should now run.
    public mutating func completePass() -> Bool {
        switch state {
        case .idle:
            return false
        case .running:
            state = .idle
            return false
        case .runningWithPendingFollowUp:
            state = .running
            return true
        }
    }

    public mutating func reset() {
        state = .idle
    }
}
