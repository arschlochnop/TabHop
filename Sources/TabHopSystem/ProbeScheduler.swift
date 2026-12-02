import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import TabHopCore
import TabHopPrivateAPI

/// Schedules background remote-token AX handle probing per application on a bounded `OperationQueue`,
/// completely decoupled from fast reconciliation on `workQueue`.
/// All state mutations occur on `workQueue`.
final class ProbeScheduler: @unchecked Sendable {
    struct ProbeRequest: Sendable {
        let app: AppSnapshot
        let targetWindowIDs: Set<WindowID>
        let candidatesByID: [WindowID: UnresolvedWindowCandidate]
        let wsRowsByWid: [CGWindowID: WindowServerWindowRow]
        let spaces: ManagedSpacesSnapshot
        let cgBoundsByWid: [CGWindowID: WindowRect]
        let appUnresponsive: Bool
    }

    private struct AppProbeState {
        var roundsUsed: Int = 0
        var trackedWindowIDs: Set<WindowID> = []
        var isInFlight: Bool = false
        var pendingDelayItem: DispatchWorkItem?
        var latestRequest: ProbeRequest?
    }

    static let maxProbeRounds = 4
    private static let initialProbeDelay: TimeInterval = 0.0
    private static let followUpProbeDelay: TimeInterval = 0.35
    private static let unresponsiveBackoff: [TimeInterval] = [0.5, 1.0, 2.0, 3.5]

    private let workQueue: DispatchQueue
    private let probeQueue: OperationQueue
    private let bridge: any WindowServerBridge
    private let resolver: WindowResolver

    private var appStates: [pid_t: AppProbeState] = [:]
    private var remoteTokenCursors: [pid_t: UInt64] = [:]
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
        remoteTokenCursors.removeAll()
    }

    func cancel(pid: pid_t) {
        if let state = appStates.removeValue(forKey: pid) {
            state.pendingDelayItem?.cancel()
        }
    }

    func clearCursor(pid: pid_t) {
        remoteTokenCursors.removeValue(forKey: pid)
    }

    /// Registers unresolved windows for background probing.
    /// - Parameters:
    ///   - request: Candidate metadata and WindowServer snapshot for the app.
    ///   - isFollowUp: `false` when triggered immediately after a fast pass (runs right away if idle);
    ///                 `true` when re-scheduled after a prior probe round still had unresolved windows.
    func schedule(_ request: ProbeRequest, isFollowUp: Bool) {
        guard isActive, !request.targetWindowIDs.isEmpty else {
            cancel(pid: request.app.pid)
            return
        }

        let pid = request.app.pid
        var state = appStates[pid] ?? AppProbeState()

        // If new unresolved window IDs appeared for this app, reset its round counter.
        if !request.targetWindowIDs.isSubset(of: state.trackedWindowIDs) {
            state.roundsUsed = 0
            state.trackedWindowIDs = request.targetWindowIDs
        }
        state.latestRequest = request

        // Already running or already waiting on a scheduled timer for this app.
        if state.isInFlight || state.pendingDelayItem != nil {
            appStates[pid] = state
            return
        }

        let allowedRounds = Self.maxProbeRounds + 1
        guard state.roundsUsed < allowedRounds else {
            appStates[pid] = state
            return
        }

        let roundIndex = state.roundsUsed
        state.roundsUsed += 1

        let delay: TimeInterval
        if request.appUnresponsive {
            delay = Self.unresponsiveBackoff[min(roundIndex, Self.unresponsiveBackoff.count - 1)]
        } else if !isFollowUp && roundIndex == 0 {
            delay = Self.initialProbeDelay
        } else {
            delay = Self.followUpProbeDelay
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
        let startCursor = remoteTokenCursors[pid] ?? 0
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
                startElementID: startCursor,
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

            let result = AppResolutionResult(
                pid: pid,
                resolvedWindows: resolvedWindows,
                resolvedElements: resolvedElements,
                unresolvedCandidates: stillUnresolved,
                observedWSWindowIDs: Set(request.wsRowsByWid.keys.map { WindowID(UInt64($0)) }),
                focusedID: nil,
                apiDisabled: scan.apiDisabled,
                appUnresponsive: scan.appUnresponsive,
                didCompleteCleanSweep: scan.didCompleteCleanSweep,
                isIncrementalProbe: true,
                probedWindowIDs: request.targetWindowIDs
            )

            self.workQueue.async { [weak self] in
                guard let self, self.isActive else { return }
                self.remoteTokenCursors[pid] = scan.nextElementID
                self.appStates[pid]?.isInFlight = false
                self.onProbeCompleted?(request.app, result)
            }
        }

        probeQueue.addOperation(operation)
    }
}
