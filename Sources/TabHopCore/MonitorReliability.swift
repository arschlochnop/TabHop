import Foundation

/// Tracks runtime health of the private WindowServer bridge per endpoint.
/// Distinguishes permanent symbol unavailability from transient WindowServer hiccups
/// (e.g. sleep/wake or display hotplug), prevents one healthy endpoint from masking
/// another broken endpoint, and supports automatic recovery when all endpoints succeed again.
public struct FullModeHealthTracker: Equatable, Sendable {
    public enum Endpoint: String, CaseIterable, Hashable, Sendable {
        case managedSpaces
        case allSpaceWindowRows
    }

    public let hasRequiredSymbols: Bool
    public let failureThreshold: Int
    public private(set) var consecutiveFailuresByEndpoint: [Endpoint: Int]
    public private(set) var isDegraded: Bool

    public init(hasRequiredSymbols: Bool, failureThreshold: Int = 5) {
        self.hasRequiredSymbols = hasRequiredSymbols
        self.failureThreshold = max(1, failureThreshold)
        self.consecutiveFailuresByEndpoint = Dictionary(
            uniqueKeysWithValues: Endpoint.allCases.map { ($0, 0) }
        )
        self.isDegraded = !hasRequiredSymbols
    }

    public var isFullModeActive: Bool {
        hasRequiredSymbols && !isDegraded
    }

    public func consecutiveFailures(for endpoint: Endpoint) -> Int {
        consecutiveFailuresByEndpoint[endpoint] ?? 0
    }

    /// Records a successful call for `endpoint`.
    /// Resets only `endpoint`'s failure streak; recovers full mode only once no endpoint
    /// remains at or above `failureThreshold`.
    /// Returns `true` if `isFullModeActive` transitioned from `false` to `true`.
    @discardableResult
    public mutating func recordSuccess(for endpoint: Endpoint) -> Bool {
        guard hasRequiredSymbols else { return false }
        consecutiveFailuresByEndpoint[endpoint] = 0
        if isDegraded && consecutiveFailuresByEndpoint.values.allSatisfy({ $0 < failureThreshold }) {
            isDegraded = false
            return true
        }
        return false
    }

    /// Records a failed call for `endpoint`.
    /// Transitions to degraded once `endpoint` reaches `failureThreshold` consecutive failures.
    /// Returns `true` if `isFullModeActive` transitioned from `true` to `false`.
    @discardableResult
    public mutating func recordFailure(for endpoint: Endpoint) -> Bool {
        guard hasRequiredSymbols else { return false }
        let nextCount = (consecutiveFailuresByEndpoint[endpoint] ?? 0) + 1
        consecutiveFailuresByEndpoint[endpoint] = nextCount
        if !isDegraded && nextCount >= failureThreshold {
            isDegraded = true
            return true
        }
        return false
    }
}

/// Core-level outcome of a single remote-token probe step.
public enum ProbeStopOutcome: Equatable, Sendable {
    case foundAll
    case spanCompleted
    case timeBudgetReached
    case appUnresponsive
    case apiDisabled
}

/// Per-application cumulative remote-token coverage state.
public struct AppProbeCoverageState: Equatable, Sendable {
    public var cursor: UInt64
    public var pendingWindowIDs: Set<WindowID>
    public var coveredUpperBound: UInt64

    public init(
        cursor: UInt64 = 0,
        pendingWindowIDs: Set<WindowID> = [],
        coveredUpperBound: UInt64 = 0
    ) {
        self.cursor = cursor
        self.pendingWindowIDs = pendingWindowIDs
        self.coveredUpperBound = coveredUpperBound
    }
}

/// Escalating cooldown entry for a window that remained unresolvable after full coverage.
public struct ProbeCooldownState: Equatable, Sendable {
    public var level: Int
    public var until: TimeInterval

    public init(level: Int, until: TimeInterval) {
        self.level = level
        self.until = until
    }
}

/// Cumulative-coverage probe tracker with escalating cooldown (`30s → 2m → 10m` cap).
/// - Tracks per-app `[0, coverageLimit)` continuous remote-token coverage instead of round counts.
/// - Resets cursor & coverage to 0 whenever a new unresolved window joins an app's pending set.
/// - Time-budget truncation simply pauses and resumes from `cursor` on the next step.
/// - Unresponsive / permission-disabled stops never advance cursor or coverage.
/// - Only when `coveredUpperBound >= coverageLimit` cleanly do still-unresolved windows enter
///   escalating cooldown and `previouslyFailedIDs` (silent background re-probing, zero ghost flash).
/// - Space switches / wake relax cooldown by 1 escalation level (capping remaining duration to the
///   lower tier without clearing level 0's remaining timer).
public struct ProbeCoverageTracker: Equatable, Sendable {
    public enum UnresolvedAction: Equatable, Sendable {
        case retainConfirmedRecord
        case emitProvisionalAndContinueProbe
        case suppressDisplayAndContinueProbe
        case dropAsUnresolvable
    }

    public static let defaultCoverageLimit: UInt64 = 16_384
    public static let defaultCooldownDurations: [TimeInterval] = [30.0, 120.0, 600.0]

    public let coverageLimit: UInt64
    public let cooldownDurations: [TimeInterval]
    public private(set) var appStates: [Int32: AppProbeCoverageState] = [:]
    public private(set) var cooldowns: [WindowID: ProbeCooldownState] = [:]
    public private(set) var previouslyFailedIDs: Set<WindowID> = []

    public init(
        coverageLimit: UInt64 = ProbeCoverageTracker.defaultCoverageLimit,
        cooldownDurations: [TimeInterval] = ProbeCoverageTracker.defaultCooldownDurations
    ) {
        self.coverageLimit = max(512, coverageLimit)
        self.cooldownDurations = cooldownDurations.isEmpty ? Self.defaultCooldownDurations : cooldownDurations
    }

    public func isInCooldown(_ windowID: WindowID, at now: TimeInterval) -> Bool {
        guard let entry = cooldowns[windowID] else { return false }
        return now < entry.until
    }

    public func activeCooldownIDs(at now: TimeInterval) -> Set<WindowID> {
        var active = Set<WindowID>()
        for (id, entry) in cooldowns where now < entry.until {
            active.insert(id)
        }
        return active
    }

    public func startCursor(forPID pid: Int32) -> UInt64 {
        appStates[pid]?.cursor ?? 0
    }

    /// Marks `windowID` as AX-confirmed, clearing cooldown, failure history, and pending set membership.
    public mutating func markResolved(_ windowID: WindowID) {
        cooldowns.removeValue(forKey: windowID)
        previouslyFailedIDs.remove(windowID)
        for pid in Array(appStates.keys) {
            if var state = appStates[pid], state.pendingWindowIDs.remove(windowID) != nil {
                if state.pendingWindowIDs.isEmpty {
                    appStates.removeValue(forKey: pid)
                } else {
                    appStates[pid] = state
                }
            }
        }
    }

    /// Determines display & probing action for an unresolved candidate.
    public func decideDisplayForUnresolved(
        windowID: WindowID,
        hasConfirmedPriorRecord: Bool,
        isMinimized: Bool,
        now: TimeInterval
    ) -> UnresolvedAction {
        if hasConfirmedPriorRecord {
            return .retainConfirmedRecord
        }
        if isInCooldown(windowID, at: now) {
            return .dropAsUnresolvable
        }
        // Minimized windows without an AX handle cannot be unminimized when clicked,
        // so never emit a non-interactive provisional tile; still allow silent background probing.
        if isMinimized {
            return .suppressDisplayAndContinueProbe
        }
        if previouslyFailedIDs.contains(windowID) {
            return .suppressDisplayAndContinueProbe
        }
        return .emitProvisionalAndContinueProbe
    }

    /// Registers `windowIDs` for probing under `pid`, returning the subset eligible to probe now
    /// (excluding windows currently in active cooldown). Resets cursor & coverage to 0 whenever a
    /// new window ID joins the app's pending set.
    @discardableResult
    public mutating func registerPending(
        pid: Int32,
        windowIDs: Set<WindowID>,
        now: TimeInterval
    ) -> Set<WindowID> {
        let eligible = windowIDs.filter { !isInCooldown($0, at: now) }
        guard !eligible.isEmpty else {
            appStates.removeValue(forKey: pid)
            return []
        }

        var state = appStates[pid] ?? AppProbeCoverageState()
        if !eligible.isSubset(of: state.pendingWindowIDs) {
            // New unresolved window appeared for this app: restart continuous coverage from 0.
            state.cursor = 0
            state.coveredUpperBound = 0
        }
        state.pendingWindowIDs = eligible
        appStates[pid] = state
        return eligible
    }

    /// Records one completed probe step for `pid`.
    /// Returns the set of window IDs that just completed full `[0, coverageLimit)` coverage without
    /// resolution and entered escalating cooldown.
    @discardableResult
    public mutating func recordProbeStep(
        pid: Int32,
        resolvedIDs: Set<WindowID>,
        stillUnresolvedIDs: Set<WindowID>,
        nextCursor: UInt64,
        outcome: ProbeStopOutcome,
        now: TimeInterval
    ) -> Set<WindowID> {
        for id in resolvedIDs {
            markResolved(id)
        }

        var state = appStates[pid] ?? AppProbeCoverageState(pendingWindowIDs: stillUnresolvedIDs)
        state.pendingWindowIDs.subtract(resolvedIDs)

        switch outcome {
        case .appUnresponsive, .apiDisabled:
            // Do NOT advance cursor or coverage when the app failed to respond.
            if !stillUnresolvedIDs.isEmpty {
                state.pendingWindowIDs.formUnion(stillUnresolvedIDs)
                appStates[pid] = state
            } else if state.pendingWindowIDs.isEmpty {
                appStates.removeValue(forKey: pid)
            } else {
                appStates[pid] = state
            }
            return []

        case .foundAll:
            state.cursor = max(state.cursor, nextCursor)
            state.coveredUpperBound = max(state.coveredUpperBound, nextCursor)
            if state.pendingWindowIDs.isEmpty && stillUnresolvedIDs.isEmpty {
                appStates.removeValue(forKey: pid)
            } else {
                state.pendingWindowIDs = stillUnresolvedIDs
                appStates[pid] = state
            }
            return []

        case .spanCompleted, .timeBudgetReached:
            state.cursor = max(state.cursor, nextCursor)
            state.coveredUpperBound = max(state.coveredUpperBound, nextCursor)
            state.pendingWindowIDs = stillUnresolvedIDs

            guard !stillUnresolvedIDs.isEmpty else {
                appStates.removeValue(forKey: pid)
                return []
            }

            if state.coveredUpperBound >= coverageLimit {
                // Full responsive coverage achieved with no AX handle found -> escalate cooldown.
                for id in stillUnresolvedIDs {
                    let nextLevel: Int
                    if let existing = cooldowns[id] {
                        nextLevel = min(existing.level + 1, cooldownDurations.count - 1)
                    } else {
                        nextLevel = 0
                    }
                    let duration = cooldownDurations[nextLevel]
                    cooldowns[id] = ProbeCooldownState(level: nextLevel, until: now + duration)
                    previouslyFailedIDs.insert(id)
                }
                appStates.removeValue(forKey: pid)
                return stillUnresolvedIDs
            }

            appStates[pid] = state
            return []
        }
    }

    /// Relaxes escalating cooldowns by one tier on Space change / wake:
    /// - Level > 0: decrements level by 1 and caps remaining `until` to `now + duration(newLevel)`.
    /// - Level == 0: keeps level 0 and leaves the remaining 30s timer intact.
    public mutating func relaxCooldowns(at now: TimeInterval) {
        for (id, entry) in cooldowns {
            guard entry.level > 0 else { continue }
            let lowerLevel = entry.level - 1
            let cappedUntil = min(entry.until, now + cooldownDurations[lowerLevel])
            cooldowns[id] = ProbeCooldownState(level: lowerLevel, until: cappedUntil)
        }
    }

    public mutating func pruneVanished(keeping liveWindowIDs: Set<WindowID>) {
        cooldowns = cooldowns.filter { liveWindowIDs.contains($0.key) }
        previouslyFailedIDs = previouslyFailedIDs.intersection(liveWindowIDs)
        for pid in Array(appStates.keys) {
            if var state = appStates[pid] {
                state.pendingWindowIDs = state.pendingWindowIDs.intersection(liveWindowIDs)
                if state.pendingWindowIDs.isEmpty {
                    appStates.removeValue(forKey: pid)
                } else {
                    appStates[pid] = state
                }
            }
        }
    }

    public mutating func removeApp(pid: Int32, windowIDs: Set<WindowID>) {
        appStates.removeValue(forKey: pid)
        for id in windowIDs {
            cooldowns.removeValue(forKey: id)
            previouslyFailedIDs.remove(id)
        }
    }

    public mutating func reset() {
        appStates.removeAll()
        cooldowns.removeAll()
        previouslyFailedIDs.removeAll()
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

/// Detects the macOS TCC "stale signature" state where `AXIsProcessTrusted()` still reports `true`
/// (e.g. after upgrading or re-signing the app bundle), yet real Accessibility calls consistently
/// fail with `.apiDisabled` across multiple target apps.
///
/// Threshold: at least `minimumConsecutiveFailures` (default 3) consecutive `.apiDisabled` errors
/// spanning at least `minimumDistinctPIDs` (default 2) distinct application PIDs before entering
/// `isSuspectedStale`, avoiding false positives from a single misbehaving app.
public struct AccessibilityPermissionHealthTracker: Equatable, Sendable {
    public let minimumConsecutiveFailures: Int
    public let minimumDistinctPIDs: Int
    public private(set) var consecutiveAPIDisabledCount: Int = 0
    public private(set) var affectedPIDs: Set<Int32> = []
    public private(set) var isSuspectedStale: Bool = false

    public init(
        minimumConsecutiveFailures: Int = 3,
        minimumDistinctPIDs: Int = 2
    ) {
        self.minimumConsecutiveFailures = max(1, minimumConsecutiveFailures)
        self.minimumDistinctPIDs = max(1, minimumDistinctPIDs)
    }

    /// Records an `.apiDisabled` error returned while interacting with `pid`.
    /// Returns `true` if `isSuspectedStale` transitioned from `false` to `true`.
    @discardableResult
    public mutating func recordAPIDisabled(pid: Int32) -> Bool {
        consecutiveAPIDisabledCount += 1
        if pid > 0 {
            affectedPIDs.insert(pid)
        }
        if !isSuspectedStale
            && consecutiveAPIDisabledCount >= minimumConsecutiveFailures
            && affectedPIDs.count >= minimumDistinctPIDs
        {
            isSuspectedStale = true
            return true
        }
        return false
    }

    /// Records a healthy Accessibility call (any real AX call that did not return `.apiDisabled`).
    /// Clears the failure streak and exits `isSuspectedStale` if previously set.
    /// Returns `true` if `isSuspectedStale` transitioned from `true` to `false`.
    @discardableResult
    public mutating func recordHealthyAXCall() -> Bool {
        consecutiveAPIDisabledCount = 0
        affectedPIDs.removeAll()
        if isSuspectedStale {
            isSuspectedStale = false
            return true
        }
        return false
    }

    public mutating func reset() {
        consecutiveAPIDisabledCount = 0
        affectedPIDs.removeAll()
        isSuspectedStale = false
    }
}
