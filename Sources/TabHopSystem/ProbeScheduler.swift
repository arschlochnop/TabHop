import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import TabHopCore
import TabHopPrivateAPI

/// Schedules background remote-token AX handle probing per application on a bounded `OperationQueue`,
/// completely decoupled from fast reconciliation on `workQueue`.
/// Cursor progression and coverage completion live in `ProbeCoverageTracker` (TabHopCore).
/// All mutating methods must be called on `workQueue`.
final class ProbeScheduler: @unchecked Sendable {
    struct ProbeRequest: Sendable {
        let app: AppSnapshot
        let targetWindowIDs: Set<WindowID>
        let startCursor: UInt64
        let candidatesByID: [WindowID: UnresolvedWindowCandidate]
        let wsRowsByWid: [CGWindowID: WindowServerWindowRow]
        let spaces: ManagedSpacesSnapshot
        let cgBoundsByWid: [CGWindowID: WindowRect]
        let appUnresponsive: Bool
    }

    private struct AppProbeState {
        var unresponsiveRetries: Int = 0
        var isInFlight: Bool = false
        var pendingDelayItem: DispatchWorkItem?
        var latestRequest: ProbeRequest?
    }

    private static let initialProbeDelay: TimeInterval = 0.0
    private static let continuationStepDelay: TimeInterval = 0.15
    private static let unresponsiveBackoff: [TimeInterval] = [0.5, 1.0, 2.0, 3.5]

    private let workQueue: DispatchQueue
    private let probeQueue: OperationQueue
    private let bridge: any WindowServerBridge
    private let resolver: WindowResolver

    private var appStates: [pid_t: AppProbeState] = [:]
    private var isActive = false

    /// Called on `workQueue` when a background probe operation finishes.
    var onProbeCompleted: ((AppSnapshot, AppResolutionResult) -> Void)?

    init(
        workQueue: DispatchQueue,
        bridge: any WindowServerBridge,
        resolver: WindowResolver,
        maxConcurrentProbes: Int = 3
    ) {
        self.workQueue = workQueue
        self.bridge = bridge
        self.resolver = resolver

        let queue = OperationQueue()
        queue.name = "com.tabhop.window-monitor.probe"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = max(1, maxConcurrentProbes)
        self.probeQueue = queue
    }

    func start() {
        isActive = true
    }

    func stop() {
        isActive = false
        probeQueue.cancelAllOperations()
        for (_, state) in appStates {
            state.pendingDelayItem?.cancel()
        }
        appStates.removeAll()
    }

    func cancel(pid: pid_t) {
        if let state = appStates.removeValue(forKey: pid) {
            state.pendingDelayItem?.cancel()
        }
    }

    /// Registers unresolved windows for background probing.
    /// - Parameters:
    ///   - request: Candidate metadata, WindowServer snapshot, and starting cursor from `ProbeCoverageTracker`.
    ///   - isFollowUp: `false` on immediate handoff from fast pass; `true` on continuation step after a prior probe.
    func schedule(_ request: ProbeRequest, isFollowUp: Bool) {
        guard isActive, !request.targetWindowIDs.isEmpty else {
            cancel(pid: request.app.pid)
            return
        }

        let pid = request.app.pid
        var state = appStates[pid] ?? AppProbeState()
        state.latestRequest = request

        // Already running or already waiting on a scheduled timer for this app.
        if state.isInFlight || state.pendingDelayItem != nil {
            appStates[pid] = state
            return
        }

        let delay: TimeInterval
        if request.appUnresponsive {
            // Bound automatic retries while an app remains frozen so we never spin idle timers;
            // ProbeCoverageTracker never advances cursor while unresponsive, so the next ⌥Tab
            // or Space switch resumes cleanly once the app recovers.
            guard state.unresponsiveRetries < Self.unresponsiveBackoff.count else {
                appStates[pid] = state
                return
            }
            delay = Self.unresponsiveBackoff[state.unresponsiveRetries]
            state.unresponsiveRetries += 1
        } else {
            state.unresponsiveRetries = 0
            delay = isFollowUp ? Self.continuationStepDelay : Self.initialProbeDelay
        }

        if delay <= 0 {
            state.isInFlight = true
            appStates[pid] = state
            dispatchProbeOperation(for: request)
        } else {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.isActive else { return }
                guard var current = self.appStates[pid] else { return }
                current.pendingDelayItem = nil
                guard !current.isInFlight, let latest = current.latestRequest, !latest.targetWindowIDs.isEmpty else {
                    self.appStates[pid] = current
                    return
                }
                current.isInFlight = true
                self.appStates[pid] = current
                self.dispatchProbeOperation(for: latest)
            }
            state.pendingDelayItem = item
            appStates[pid] = state
            workQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func dispatchProbeOperation(for request: ProbeRequest) {
        let pid = request.app.pid
        let missingWids = Set(request.targetWindowIDs.compactMap { UInt32(exactly: $0.rawValue).map { CGWindowID($0) } })

        guard !missingWids.isEmpty else {
            appStates[pid]?.isInFlight = false
            return
        }

        let operation = BlockOperation { [weak self] in
            guard let self else { return }
            let scan = self.bridge.resolveMissingAXElements(
                pid: pid,
                missingWindowIDs: missingWids,
                startElementID: request.startCursor,
                timeBudgetSeconds: 0.25
            )

            var resolvedWindows: [WindowMetadata] = []
            var resolvedElements: [(WindowID, AXUIElement)] = []
            var stillUnresolved: [UnresolvedWindowCandidate] = []

            for wid in missingWids {
                let windowID = WindowID(UInt64(wid))
                let row = request.wsRowsByWid[wid]
                let candidate = request.candidatesByID[windowID]
                let spaceLocation = candidate?.spaceLocation ?? {
                    let sids = row?.spaceIDs ?? (self.bridge.spaces(for: wid) ?? [])
                    return WindowResolver.mapSpaceClassification(request.spaces.classify(spaceIDs: sids))
                }()
                let isFullscreen: Bool
                if case .fullscreen = spaceLocation { isFullscreen = true } else { isFullscreen = false }

                if let el = scan.found[wid] {
                    if let meta = self.resolver.buildMetadata(
                        for: el,
                        wid: wid,
                        app: request.app,
                        row: row,
                        spaceLocation: spaceLocation,
                        isFullscreen: isFullscreen,
                        cgBoundsByWid: request.cgBoundsByWid
                    ) {
                        resolvedWindows.append(meta)
                        resolvedElements.append((windowID, el))
                    }
                } else if let candidate {
                    stillUnresolved.append(candidate)
                }
            }

            let coreOutcome = Self.mapStopReason(scan.stopReason)
            let result = AppResolutionResult(
                pid: pid,
                resolvedWindows: resolvedWindows,
                resolvedElements: resolvedElements,
                unresolvedCandidates: stillUnresolved,
                observedWSWindowIDs: Set(request.wsRowsByWid.keys.map { WindowID(UInt64($0)) }),
                focusedID: nil,
                apiDisabled: scan.apiDisabled,
                appUnresponsive: scan.appUnresponsive,
                probeOutcome: coreOutcome,
                probeNextCursor: scan.nextElementID,
                isIncrementalProbe: true,
                probedWindowIDs: request.targetWindowIDs
            )

            self.workQueue.async { [weak self] in
                guard let self, self.isActive else { return }
                self.appStates[pid]?.isInFlight = false
                self.onProbeCompleted?(request.app, result)
            }
        }

        probeQueue.addOperation(operation)
    }

    private static func mapStopReason(_ reason: RemoteTokenScanStopReason) -> ProbeStopOutcome {
        switch reason {
        case .foundAll:
            return .foundAll
        case .spanCompleted:
            return .spanCompleted
        case .timeBudgetReached:
            return .timeBudgetReached
        case .appUnresponsive:
            return .appUnresponsive
        case .apiDisabled:
            return .apiDisabled
        }
    }
}
