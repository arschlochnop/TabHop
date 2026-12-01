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

/// Decides how to handle a WindowServer row whose AX handle was not resolved in the current pass.
/// - Previously AX-confirmed windows are always retained across transient probe misses.
/// - Unresponsive / timed-out probe rounds NEVER count toward expiration, preventing frozen or
///   slow-booting apps from having their real other-Space windows blacklisted.
/// - Only genuinely responsive probe sweeps that still find no AX handle count toward expiration,
///   and expiration uses a bounded cooldown (also cleared on Space change / wake) rather than
///   permanent blacklisting.
public struct ProvisionalWindowTracker: Equatable, Sendable {
    public enum UnresolvedAction: Equatable, Sendable {
        case retainConfirmedRecord
        case emitProvisionalAndContinueProbe
        case dropAsUnresolvable
    }

    public let maxUnresolvedPasses: Int
    public let cooldownSeconds: TimeInterval
    public private(set) var provisionalPassCounts: [WindowID: Int] = [:]
    public private(set) var exhaustedUnresolvableUntil: [WindowID: TimeInterval] = [:]

    public init(maxUnresolvedPasses: Int = 4, cooldownSeconds: TimeInterval = 30.0) {
        self.maxUnresolvedPasses = max(1, maxUnresolvedPasses)
        self.cooldownSeconds = max(1.0, cooldownSeconds)
    }

    /// Window IDs currently in active cooldown (should be skipped during remote-token probing).
    public func activeExhaustedIDs(at now: TimeInterval) -> Set<WindowID> {
        var active = Set<WindowID>()
        for (id, expiry) in exhaustedUnresolvableUntil where now < expiry {
            active.insert(id)
        }
        return active
    }

    /// Marks `windowID` as AX-confirmed, clearing any provisional/cooldown state.
    public mutating func markResolved(_ windowID: WindowID) {
        provisionalPassCounts.removeValue(forKey: windowID)
        exhaustedUnresolvableUntil.removeValue(forKey: windowID)
    }

    /// Clears all temporary unresolvable cooldowns (e.g. on Space change or wake from sleep)
    /// so windows get a fresh probe opportunity.
    public mutating func clearExhaustedCooldowns() {
        exhaustedUnresolvableUntil.removeAll()
        provisionalPassCounts.removeAll()
    }

    /// Determines whether an unresolved WindowServer entry should keep its confirmed record,
    /// remain temporarily provisional for continuation probing, or be dropped during cooldown.
    public mutating func decideForUnresolved(
        windowID: WindowID,
        hasConfirmedPriorRecord: Bool,
        didCompleteResponsiveProbe: Bool,
        now: TimeInterval
    ) -> UnresolvedAction {
        if hasConfirmedPriorRecord {
            provisionalPassCounts.removeValue(forKey: windowID)
            exhaustedUnresolvableUntil.removeValue(forKey: windowID)
            return .retainConfirmedRecord
        }

        if let expiry = exhaustedUnresolvableUntil[windowID] {
            if now < expiry {
                return .dropAsUnresolvable
            }
            // Cooldown expired: give the window a fresh chance to probe.
            exhaustedUnresolvableUntil.removeValue(forKey: windowID)
            provisionalPassCounts.removeValue(forKey: windowID)
        }

        // Never count rounds where the app was unresponsive/frozen or timed out without
        // completing a responsive scan pass — otherwise booting/busy apps lose real windows.
        guard didCompleteResponsiveProbe else {
            return .emitProvisionalAndContinueProbe
        }

        let nextPass = (provisionalPassCounts[windowID] ?? 0) + 1
        if nextPass > maxUnresolvedPasses {
            provisionalPassCounts.removeValue(forKey: windowID)
            exhaustedUnresolvableUntil[windowID] = now + cooldownSeconds
            return .dropAsUnresolvable
        }

        provisionalPassCounts[windowID] = nextPass
        return .emitProvisionalAndContinueProbe
    }

    /// Removes tracking entries for windows that no longer exist in WindowServer.
    public mutating func pruneVanished(keeping liveWindowIDs: Set<WindowID>) {
        provisionalPassCounts = provisionalPassCounts.filter { liveWindowIDs.contains($0.key) }
        exhaustedUnresolvableUntil = exhaustedUnresolvableUntil.filter { liveWindowIDs.contains($0.key) }
    }

    /// Removes tracking entries for a specific set of window IDs (e.g. terminated app).
    public mutating func removeAll(windowIDs: Set<WindowID>) {
        for id in windowIDs {
            provisionalPassCounts.removeValue(forKey: id)
            exhaustedUnresolvableUntil.removeValue(forKey: id)
        }
    }

    public mutating func reset() {
        provisionalPassCounts.removeAll()
        exhaustedUnresolvableUntil.removeAll()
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
