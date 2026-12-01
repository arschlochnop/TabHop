import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import TabHopCore
import TabHopPrivateAPI

fileprivate final class AXObserverContext {
    let pid: pid_t
    weak var monitor: WindowMonitor?

    init(pid: pid_t, monitor: WindowMonitor) {
        self.pid = pid
        self.monitor = monitor
    }
}

public final class WindowMonitor: @unchecked Sendable {
    private final class AppObserverEntry {
        let observer: AXObserver
        let context: AXObserverContext
        var isAppSubscribed: Bool = false
        var subscribedWindowElements: [WindowID: AXUIElement] = [:]

        init(observer: AXObserver, context: AXObserverContext) {
            self.observer = observer
            self.context = context
        }
    }

    private struct RetryState {
        var attempts: Int = 0
        var workItem: DispatchWorkItem?
    }

    private struct SnapshotState: @unchecked Sendable {
        var items: [WindowItem] = []
        var iconsByPID: [pid_t: NSImage] = [:]
        var activeFocusedWindowID: WindowID?
    }

    private struct AppSnapshot: Sendable {
        let pid: pid_t
        let bundleIdentifier: String?
        let localizedName: String
        let isHidden: Bool
        let isActive: Bool
    }

    private struct UnresolvedCandidate: Sendable {
        let windowID: WindowID
        let windowNumber: UInt32
        let spaceLocation: WindowSpaceLocation
        let isFullscreen: Bool
        let isMinimized: Bool
        let isAppHidden: Bool
        let frame: WindowRect?
        let hasWSRow: Bool
    }

    private struct PerAppResult: @unchecked Sendable {
        let pid: pid_t
        let resolvedWindows: [WindowMetadata]
        let resolvedElements: [(WindowID, AXUIElement)]
        let unresolvedCandidates: [UnresolvedCandidate]
        let observedWSWindowIDs: Set<WindowID>
        let focusedID: WindowID?
        let nextCursor: UInt64?
        let apiDisabled: Bool
        let appUnresponsive: Bool
        let didCompleteCleanSweep: Bool
    }

    private struct BatchCollectorState: @unchecked Sendable {
        var timedOut = false
        var completed: [PerAppResult] = []
    }

    private struct ProbeContinuationState {
        var roundsUsed: Int = 0
        var trackedWindowIDs: Set<WindowID> = []
        var workItem: DispatchWorkItem?
    }

    public let registry = AXElementRegistry()
    public let bridge: any WindowServerBridge

    private let workQueue = DispatchQueue(label: "com.tabhop.window-monitor.work", qos: .userInitiated)
    private let resolveQueue = DispatchQueue(
        label: "com.tabhop.window-monitor.resolve",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let observerThread = AXObserverRunLoopThread()
    private let snapshotLock = OSAllocatedUnfairLock(initialState: SnapshotState())
    private let reconcileCoalescerLock = OSAllocatedUnfairLock(initialState: ReconcileCoalescer())

    private var store: WindowListStore
    private var appObservers: [pid_t: AppObserverEntry] = [:]
    private var observerRetries: [pid_t: RetryState] = [:]
    private var remoteTokenCursors: [pid_t: UInt64] = [:]
    private var probeContinuations: [pid_t: ProbeContinuationState] = [:]
    private var provisionalTracker = ProvisionalWindowTracker(maxUnresolvedPasses: WindowMonitor.maxProbeContinuationRounds)
    private var fullModePassGeneration: UInt64 = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var isRunning = false
    private let selfPID: pid_t = ProcessInfo.processInfo.processIdentifier

    public var onWindowsChanged: (@Sendable ([WindowItem]) -> Void)?
    public var onAccessibilityDisabled: (@Sendable () -> Void)?
    public var onFullModeAvailabilityChanged: (@Sendable (Bool) -> Void)?

    private static let maxProbeContinuationRounds = 4
    private static let probeContinuationDelay: TimeInterval = 0.35

    private static let appNotifications: [String] = [
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXApplicationActivatedNotification,
    ]

    private static let perWindowNotifications: [String] = [
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXTitleChangedNotification,
    ]

    private static let retryBackoffDelays: [TimeInterval] = [0.2, 0.5, 1.0, 2.0, 4.0]

    public init(
        bridge: (any WindowServerBridge)? = nil,
        filterConfig: WindowFilterConfig = WindowFilterConfig()
    ) {
        var config = filterConfig
        config.selfPID = ProcessInfo.processInfo.processIdentifier

        if let bridge {
            self.bridge = bridge
            config.includeHiddenApps = bridge.isFullModeAvailable
            config.includeOtherSpaces = bridge.isFullModeAvailable
            self.store = WindowListStore(filterConfig: config)
        } else {
            final class AvailabilityRelay: @unchecked Sendable {
                weak var monitor: WindowMonitor?
            }
            let relay = AvailabilityRelay()
            let privateBridge = PrivateWindowServerBridge { isAvailable in
                relay.monitor?.handleBridgeAvailabilityChanged(isAvailable)
            }
            self.bridge = privateBridge
            config.includeHiddenApps = privateBridge.isFullModeAvailable
            config.includeOtherSpaces = privateBridge.isFullModeAvailable
            self.store = WindowListStore(filterConfig: config)
            relay.monitor = self
        }
    }

    private func handleBridgeAvailabilityChanged(_ isAvailable: Bool) {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.store.filterConfig.includeHiddenApps = isAvailable
            self.store.filterConfig.includeOtherSpaces = isAvailable
            self.onFullModeAvailabilityChanged?(isAvailable)
            self.publishSnapshot()
        }
    }

    deinit {
        stop()
    }

    // MARK: - Public API (Main Thread Safe, O(1))

    public var isFullModeAvailable: Bool {
        bridge.isFullModeAvailable
    }

    public func currentWindows() -> [WindowItem] {
        snapshotLock.withLock { $0.items }
    }

    public func currentFocusedWindowID() -> WindowID? {
        snapshotLock.withLock { $0.activeFocusedWindowID }
    }

    public func icon(forPID pid: pid_t) -> NSImage? {
        snapshotLock.withLock { $0.iconsByPID[pid] }
    }

    public func updateFilterConfig(_ config: WindowFilterConfig) {
        var updated = config
        updated.selfPID = selfPID
        updated.includeHiddenApps = bridge.isFullModeAvailable
        updated.includeOtherSpaces = bridge.isFullModeAvailable
        let finalConfig = updated
        workQueue.async { [weak self] in
            guard let self else { return }
            self.store.filterConfig = finalConfig
            self.publishSnapshot()
        }
    }

    public func optimisticallyPromoteToFront(_ id: WindowID) {
        snapshotLock.withLock { state in
            state.activeFocusedWindowID = id
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            self.store.updateMinimized(id: id, isMinimized: false)
            self.store.promoteToFront(id, isOwnerAppActive: true)
            self.publishSnapshot()
        }
    }

    /// Triggered asynchronously whenever the switcher panel opens (Layer 3 freshness).
    /// Coalesced outside `workQueue` so rapid ⌥Tab presses never queue redundant reconciles.
    @MainActor
    public func reconcileOnPanelOpen() {
        requestCoalescedReconcile(isInitialSeed: false)
    }

    @MainActor
    private func requestCoalescedReconcile(isInitialSeed: Bool) {
        guard isRunning else { return }
        let shouldStart = reconcileCoalescerLock.withLock { $0.requestStart() }
        guard shouldStart else { return }

        let apps = captureRunningRegularApps()
        workQueue.async { [weak self] in
            self?.runCoalescedReconcileLoop(initialApps: apps, isInitialSeed: isInitialSeed)
        }
    }

    private func runCoalescedReconcileLoop(initialApps: [AppSnapshot], isInitialSeed: Bool) {
        if isRunning {
            performReconcile(apps: initialApps, isInitialSeed: isInitialSeed)
        }

        let needsFollowUp = reconcileCoalescerLock.withLock { $0.completePass() }
        if needsFollowUp && isRunning {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else {
                    self?.reconcileCoalescerLock.withLock { $0.reset() }
                    return
                }
                let nextApps = self.captureRunningRegularApps()
                self.workQueue.async { [weak self] in
                    self?.runCoalescedReconcileLoop(initialApps: nextApps, isInitialSeed: false)
                }
            }
        }
    }

    @MainActor
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        reconcileCoalescerLock.withLock { $0.reset() }

        AXUtilities.setSystemWideTimeout(seconds: AXUtilities.defaultTimeout)
        observerThread.start()
        subscribeWorkspaceNotifications()

        let fullMode = bridge.isFullModeAvailable
        onFullModeAvailabilityChanged?(fullMode)

        requestCoalescedReconcile(isInitialSeed: true)
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        reconcileCoalescerLock.withLock { $0.reset() }

        let observersToRemove = workspaceObservers
        workspaceObservers.removeAll()
        if !observersToRemove.isEmpty {
            let center = NSWorkspace.shared.notificationCenter
            for token in observersToRemove {
                center.removeObserver(token)
            }
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }

        workQueue.sync {
            for (_, retry) in observerRetries {
                retry.workItem?.cancel()
            }
            observerRetries.removeAll()
            for (_, probe) in probeContinuations {
                probe.workItem?.cancel()
            }
            probeContinuations.removeAll()
            provisionalTracker.reset()
            fullModePassGeneration &+= 1
            remoteTokenCursors.removeAll()
            removeAllAppObservers()
            registry.removeAll()
            store = WindowListStore(filterConfig: store.filterConfig)
        }

        observerThread.stop()
        snapshotLock.withLock { state in
            state.items = []
            state.iconsByPID.removeAll()
            state.activeFocusedWindowID = nil
        }
    }

    // MARK: - Workspace Notifications

    @MainActor
    private func captureRunningRegularApps() -> [AppSnapshot] {
        var result: [AppSnapshot] = []
        var icons: [pid_t: NSImage] = [:]

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular else { continue }
            let pid = app.processIdentifier
            guard pid != selfPID else { continue }

            if let icon = app.icon {
                icons[pid] = icon
            }

            result.append(AppSnapshot(
                pid: pid,
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName ?? "App",
                isHidden: app.isHidden,
                isActive: app.isActive
            ))
        }

        let capturedIcons = icons
        snapshotLock.withLock { state in
            for (pid, icon) in capturedIcons {
                state.iconsByPID[pid] = icon
            }
        }

        return result
    }

    @MainActor
    private func subscribeWorkspaceNotifications() {
        let center = NSWorkspace.shared.notificationCenter

        let activateToken = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }

            if app.activationPolicy != .regular || app.processIdentifier == self.selfPID {
                if app.processIdentifier != self.selfPID {
                    self.snapshotLock.withLock { $0.activeFocusedWindowID = nil }
                }
                return
            }

            let snapshot = MainActor.assumeIsolated {
                self.snapshotAndCacheIcon(for: app)
            }
            self.workQueue.async { [weak self] in
                self?.handleApplicationActivated(snapshot)
            }
        }

        let launchToken = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular,
                  app.processIdentifier != self.selfPID
            else { return }

            let snapshot = MainActor.assumeIsolated {
                self.snapshotAndCacheIcon(for: app)
            }
            self.workQueue.async { [weak self] in
                self?.handleApplicationLaunched(snapshot)
            }
        }

        let terminateToken = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            let pid = app.processIdentifier
            self.snapshotLock.withLock { state in
                _ = state.iconsByPID.removeValue(forKey: pid)
            }
            self.workQueue.async { [weak self] in
                self?.handleApplicationTerminated(pid: pid)
            }
        }

        let hideToken = center.addObserver(
            forName: NSWorkspace.didHideApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            let pid = app.processIdentifier
            self.workQueue.async { [weak self] in
                guard let self else { return }
                self.store.setAppHidden(pid: pid, isHidden: true)
                self.publishSnapshot()
            }
        }

        let unhideToken = center.addObserver(
            forName: NSWorkspace.didUnhideApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular,
                  app.processIdentifier != self.selfPID
            else { return }
            let snapshot = MainActor.assumeIsolated {
                self.snapshotAndCacheIcon(for: app)
            }
            self.workQueue.async { [weak self] in
                guard let self else { return }
                self.store.setAppHidden(pid: snapshot.pid, isHidden: false)
                self.refreshSingleApp(snapshot)
                self.publishSnapshot()
            }
        }

        let spaceToken = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.workQueue.async { [weak self] in
                self?.provisionalTracker.clearExhaustedCooldowns()
            }
            MainActor.assumeIsolated {
                self?.requestCoalescedReconcile(isInitialSeed: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                MainActor.assumeIsolated {
                    self?.requestCoalescedReconcile(isInitialSeed: false)
                }
            }
        }

        let wakeToken = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.workQueue.async { [weak self] in
                self?.provisionalTracker.clearExhaustedCooldowns()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated {
                    self?.requestCoalescedReconcile(isInitialSeed: false)
                }
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                MainActor.assumeIsolated {
                    self?.requestCoalescedReconcile(isInitialSeed: false)
                }
            }
        }

        workspaceObservers = [activateToken, launchToken, terminateToken, hideToken, unhideToken, spaceToken, wakeToken]
    }

    @MainActor
    private func snapshotAndCacheIcon(for app: NSRunningApplication) -> AppSnapshot {
        let pid = app.processIdentifier
        if let icon = app.icon {
            snapshotLock.withLock { state in
                state.iconsByPID[pid] = icon
            }
        }
        return AppSnapshot(
            pid: pid,
            bundleIdentifier: app.bundleIdentifier,
            localizedName: app.localizedName ?? "App",
            isHidden: app.isHidden,
            isActive: app.isActive
        )
    }

    // MARK: - Reconciliation (Full Mode with Private Bridge vs Public Fallback)

    private func performReconcile(apps: [AppSnapshot], isInitialSeed: Bool) {
        if bridge.hasRequiredSymbols {
            if let spaces = bridge.managedSpaces(),
               let wsRows = bridge.allSpaceWindowRows(spaces: spaces)
            {
                if !store.filterConfig.includeOtherSpaces || !store.filterConfig.includeHiddenApps {
                    store.filterConfig.includeOtherSpaces = true
                    store.filterConfig.includeHiddenApps = true
                }
                performFullModeReconcile(apps: apps, spaces: spaces, wsRows: wsRows, isInitialSeed: isInitialSeed)
                return
            }

            // If full mode is still considered healthy (transient sleep/display hiccup below threshold),
            // preserve the existing window snapshot rather than wiping other-space windows.
            if bridge.isFullModeAvailable && !isInitialSeed {
                return
            }
        }

        // Degraded / public-API fallback path.
        if store.filterConfig.includeOtherSpaces || store.filterConfig.includeHiddenApps {
            store.filterConfig.includeOtherSpaces = false
            store.filterConfig.includeHiddenApps = false
            onFullModeAvailabilityChanged?(false)
        }
        performPublicFallbackReconcile(apps: apps, isInitialSeed: isInitialSeed)
    }

    private func performFullModeReconcile(
        apps: [AppSnapshot],
        spaces: ManagedSpacesSnapshot,
        wsRows: [WindowServerWindowRow],
        isInitialSeed: Bool
    ) {
        let appsByPID = Dictionary(uniqueKeysWithValues: apps.map { ($0.pid, $0) })
        let cgBoundsByWid = captureAllCGWindowBounds()

        // Ensure app-level AXObservers are attached (with backoff retry on transient failures).
        for app in apps {
            attachObserverIfNeeded(pid: app.pid)
        }

        // Filter WindowServer rows to genuine top-level regular-app windows across all spaces,
        // minimized windows, and Cmd+H hidden apps.
        var rowsByPID: [pid_t: [WindowServerWindowRow]] = [:]
        var zOrderByWid: [CGWindowID: Int] = [:]

        for row in wsRows {
            guard let app = appsByPID[row.pid] else { continue }
            guard row.level == 0, row.parentWindowID == 0, row.isDocumentSurface else { continue }

            let isLiveOrMinimizedOrHidden =
                row.isOrderedIn
                || row.isMinimizedTag
                || row.isHiddenAppTag
                || row.hasManagedDocumentTag
                || app.isHidden
            guard isLiveOrMinimizedOrHidden else { continue }

            // Reject tiny surfaces when not minimized/hidden.
            if !row.isMinimizedTag && !app.isHidden && !row.isHiddenAppTag,
               let rect = cgBoundsByWid[row.windowID],
               (rect.width < store.filterConfig.minimumWindowSize || rect.height < store.filterConfig.minimumWindowSize)
            {
                continue
            }

            rowsByPID[row.pid, default: []].append(row)
            if zOrderByWid[row.windowID] == nil {
                zOrderByWid[row.windowID] = row.zIndex
            }
        }

        // Snapshot existing store records per PID so unresolved handles retain their prior
        // metadata & MRU order instead of being dropped, and timed-out hung apps don't lose windows.
        var existingByPID: [pid_t: [WindowID: WindowMetadata]] = [:]
        for id in store.allTrackedIDs {
            if let rec = store.record(for: id) {
                existingByPID[rec.pid, default: [:]][id] = rec
            }
        }

        // Resolve per-app AXUIElements concurrently across apps (bounded concurrency & bounded inline wait)
        // so a hung app cannot stall the entire window list, while slow-but-healthy apps that finish after
        // the inline wait cap still have their results merged asynchronously on workQueue.
        fullModePassGeneration &+= 1
        let passGeneration = fullModePassGeneration
        let passTimestamp = CFAbsoluteTimeGetCurrent()
        let filterConfigSnapshot = store.filterConfig
        let exhaustedSnapshot = provisionalTracker.activeExhaustedIDs(at: passTimestamp)
        let batchLock = OSAllocatedUnfairLock(initialState: BatchCollectorState())
        let group = DispatchGroup()
        let concurrencyLimit = DispatchSemaphore(value: 8)
        let waitCap: TimeInterval = isInitialSeed ? 0.9 : 0.6

        for app in apps {
            let pidRows = rowsByPID[app.pid] ?? []
            let savedCursor = remoteTokenCursors[app.pid] ?? 0
            group.enter()
            resolveQueue.async { [weak self] in
                concurrencyLimit.wait()
                defer {
                    concurrencyLimit.signal()
                    group.leave()
                }
                guard let self else { return }
                let resolved = self.resolveAppWindowsFullMode(
                    app: app,
                    wsRows: pidRows,
                    spaces: spaces,
                    cgBoundsByWid: cgBoundsByWid,
                    exhaustedUnresolvableIDs: exhaustedSnapshot,
                    filterConfig: filterConfigSnapshot,
                    startCursor: savedCursor
                )
                let deliveredInline = batchLock.withLock { state -> Bool in
                    if state.timedOut {
                        return false
                    }
                    state.completed.append(resolved)
                    return true
                }
                if !deliveredInline {
                    self.workQueue.async { [weak self] in
                        self?.applyLatePerAppResult(
                            resolved,
                            app: app,
                            generation: passGeneration
                        )
                    }
                }
            }
        }

        _ = group.wait(timeout: .now() + waitCap)
        let perAppResults = batchLock.withLock { state -> [PerAppResult] in
            state.timedOut = true
            return state.completed
        }
        let completedPIDs = Set(perAppResults.map(\.pid))

        var allMetadata: [WindowMetadata] = []
        var liveWindowIDs = Set<WindowID>()
        var observedWSIDs = Set<WindowID>()
        var activeFocusedID: WindowID?
        var sawAPIDisabled = false

        for res in perAppResults {
            guard let app = appsByPID[res.pid] else { continue }
            if res.apiDisabled { sawAPIDisabled = true }
            if let cursor = res.nextCursor {
                remoteTokenCursors[res.pid] = cursor
            }
            for (wid, element) in res.resolvedElements {
                if let rawWid = UInt32(exactly: wid.rawValue) {
                    registry.register(element: element, pid: res.pid, windowNumber: CGWindowID(rawWid))
                }
                subscribeWindowNotifications(pid: res.pid, windowID: wid, element: element)
            }
            observedWSIDs.formUnion(res.observedWSWindowIDs)

            let priorRecords = existingByPID[res.pid] ?? [:]
            let (finalWindows, continuationIDs) = finalizePerAppWindows(
                result: res,
                app: app,
                priorRecords: priorRecords,
                now: passTimestamp
            )
            for meta in finalWindows {
                liveWindowIDs.insert(meta.id)
            }
            allMetadata.append(contentsOf: finalWindows)
            if let f = res.focusedID {
                activeFocusedID = f
            }

            if !continuationIDs.isEmpty {
                scheduleProbeContinuation(
                    pid: res.pid,
                    unresolvedIDs: continuationIDs,
                    appUnresponsive: res.appUnresponsive
                )
            } else {
                cancelProbeContinuation(pid: res.pid)
            }
        }

        // Preserve existing tracked windows for any slow/hung app that exceeded the inline wait cap
        // until its late PerAppResult arrives via applyLatePerAppResult.
        let allAppsCompleted = completedPIDs.count == apps.count
        for app in apps where !completedPIDs.contains(app.pid) {
            if let prior = existingByPID[app.pid] {
                for (id, meta) in prior {
                    allMetadata.append(meta)
                    liveWindowIDs.insert(id)
                }
            }
        }

        if allAppsCompleted {
            var keepForTracker = observedWSIDs
            keepForTracker.formUnion(liveWindowIDs)
            provisionalTracker.pruneVanished(keeping: keepForTracker)
        }

        if sawAPIDisabled {
            onAccessibilityDisabled?()
        }

        // Clean up vanished windows from registry & per-window AX subscriptions.
        let previouslyTracked = store.allTrackedIDs
        for vanishedID in previouslyTracked where !liveWindowIDs.contains(vanishedID) {
            if let handle = registry.element(for: vanishedID) {
                unsubscribeWindowNotifications(pid: handle.pid, windowID: vanishedID, element: handle.element)
            }
            registry.remove(id: vanishedID)
        }

        let zOrderedIDs = allMetadata
            .sorted { lhs, rhs in
                let lz = lhs.windowNumber.flatMap { zOrderByWid[CGWindowID($0)] } ?? Int.max
                let rz = rhs.windowNumber.flatMap { zOrderByWid[CGWindowID($0)] } ?? Int.max
                return lz < rz
            }
            .map(\.id)

        if isInitialSeed {
            store.seedInitialWindows(allMetadata, zOrderedIDs: zOrderedIDs)
            if let activeFocusedID {
                store.promoteToFront(activeFocusedID, isOwnerAppActive: true)
            }
        } else {
            store.reconcileAllWindows(allMetadata, zOrderedIDs: zOrderedIDs, focusedID: activeFocusedID)
        }

        let resolvedFocusedID = activeFocusedID
        snapshotLock.withLock { state in
            state.activeFocusedWindowID = resolvedFocusedID
        }
        publishSnapshot()
    }

    private func applyLatePerAppResult(
        _ res: PerAppResult,
        app: AppSnapshot,
        generation: UInt64
    ) {
        guard isRunning, generation == fullModePassGeneration else { return }
        if res.apiDisabled {
            onAccessibilityDisabled?()
        }
        if let cursor = res.nextCursor {
            remoteTokenCursors[res.pid] = cursor
        }

        // Guard against a late result from a slow/frozen app resurrecting windows that closed
        // (or an app that terminated) while the resolution task was in flight.
        guard let runningApp = NSRunningApplication(processIdentifier: res.pid),
              !runningApp.isTerminated
        else {
            return
        }
        let currentlyLiveWids = liveCGWindowIDs(forPID: res.pid)

        var priorRecords: [WindowID: WindowMetadata] = [:]
        for id in store.allTrackedIDs {
            if let rec = store.record(for: id), rec.pid == res.pid {
                priorRecords[id] = rec
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        let (rawFinalWindows, rawContinuationIDs) = finalizePerAppWindows(
            result: res,
            app: app,
            priorRecords: priorRecords,
            now: now
        )

        let finalWindows = rawFinalWindows.filter { meta in
            guard let rawWid = meta.windowNumber else { return true }
            return currentlyLiveWids.contains(CGWindowID(rawWid))
        }
        let incomingIDs = Set(finalWindows.map(\.id))
        let liveWindowIDSet = Set(currentlyLiveWids.map { WindowID(UInt64($0)) })
        let continuationIDs = rawContinuationIDs.intersection(liveWindowIDSet)

        for (oldID, handle) in registry.handles(forPID: res.pid) where !incomingIDs.contains(oldID) {
            unsubscribeWindowNotifications(pid: res.pid, windowID: oldID, element: handle.element)
            registry.remove(id: oldID)
        }
        for (wid, el) in res.resolvedElements where incomingIDs.contains(wid) {
            if let rawWid = UInt32(exactly: wid.rawValue) {
                registry.register(element: el, pid: res.pid, windowNumber: CGWindowID(rawWid))
            }
            subscribeWindowNotifications(pid: res.pid, windowID: wid, element: el)
        }

        let liveFocusedID = res.focusedID.flatMap { incomingIDs.contains($0) ? $0 : nil }
        store.reconcileAppWindows(pid: res.pid, windows: finalWindows, focusedID: app.isActive ? liveFocusedID : nil)
        if app.isActive, let liveFocusedID {
            snapshotLock.withLock { $0.activeFocusedWindowID = liveFocusedID }
        }

        if !continuationIDs.isEmpty {
            scheduleProbeContinuation(
                pid: res.pid,
                unresolvedIDs: continuationIDs,
                appUnresponsive: res.appUnresponsive
            )
        } else {
            cancelProbeContinuation(pid: res.pid)
        }
        publishSnapshot()
    }

    private func liveCGWindowIDs(forPID pid: pid_t) -> Set<CGWindowID> {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var result = Set<CGWindowID>()
        for entry in rawList {
            guard let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            else { continue }
            result.insert(CGWindowID(wid))
        }
        return result
    }

    private func finalizePerAppWindows(
        result: PerAppResult,
        app: AppSnapshot,
        priorRecords: [WindowID: WindowMetadata],
        now: TimeInterval
    ) -> (windows: [WindowMetadata], continuationIDs: Set<WindowID>) {
        var finalWindows = result.resolvedWindows
        var continuationIDs = Set<WindowID>()

        for meta in result.resolvedWindows {
            provisionalTracker.markResolved(meta.id)
        }

        for candidate in result.unresolvedCandidates {
            let existing = priorRecords[candidate.windowID]
            let hasConfirmedPrior = (existing != nil && existing?.isProvisional == false)
            let decision = provisionalTracker.decideForUnresolved(
                windowID: candidate.windowID,
                hasConfirmedPriorRecord: hasConfirmedPrior,
                didCompleteCleanSweep: result.didCompleteCleanSweep,
                now: now
            )

            switch decision {
            case .retainConfirmedRecord:
                if var kept = existing {
                    kept.spaceLocation = candidate.spaceLocation
                    kept.isOnCurrentSpace = candidate.spaceLocation.isOnCurrentSpace
                    kept.isFullScreen = candidate.isFullscreen
                    kept.isAppHidden = app.isHidden || candidate.isAppHidden
                    if let cgRect = candidate.frame {
                        kept.frame = cgRect
                    }
                    if candidate.hasWSRow {
                        // Reflect live WindowServer minimized bit directly so deminiaturized windows
                        // don't stay stuck as minimized.
                        kept.isMinimized = candidate.isMinimized
                    }
                    finalWindows.append(kept)
                    continuationIDs.insert(candidate.windowID)
                }

            case .emitProvisionalAndContinueProbe:
                if candidate.hasWSRow {
                    let provisional = WindowMetadata(
                        id: candidate.windowID,
                        windowNumber: candidate.windowNumber,
                        pid: app.pid,
                        bundleIdentifier: app.bundleIdentifier,
                        appName: app.localizedName,
                        title: "",
                        role: kAXWindowRole,
                        subrole: kAXStandardWindowSubrole,
                        isMinimized: candidate.isMinimized,
                        isFullScreen: candidate.isFullscreen,
                        frame: candidate.frame ?? .zero,
                        isOnCurrentSpace: candidate.spaceLocation.isOnCurrentSpace,
                        isAppHidden: app.isHidden || candidate.isAppHidden,
                        spaceLocation: candidate.spaceLocation,
                        isProvisional: true
                    )
                    finalWindows.append(provisional)
                    continuationIDs.insert(candidate.windowID)
                }

            case .suppressDisplayAndContinueProbe:
                // Previously failed probing: keep re-probing silently in the background without
                // flashing a ghost entry into the visible switcher list.
                if candidate.hasWSRow {
                    continuationIDs.insert(candidate.windowID)
                }

            case .dropAsUnresolvable:
                // Exhausted clean probe rounds without an AX handle: stay hidden during cooldown.
                break
            }
        }

        return (finalWindows, continuationIDs)
    }

    private func resolveAppWindowsFullMode(
        app: AppSnapshot,
        wsRows: [WindowServerWindowRow],
        spaces: ManagedSpacesSnapshot,
        cgBoundsByWid: [CGWindowID: WindowRect],
        exhaustedUnresolvableIDs: Set<WindowID>,
        filterConfig: WindowFilterConfig,
        startCursor: UInt64
    ) -> PerAppResult {
        let appElement = AXUIElementCreateApplication(app.pid)
        AXUtilities.setTimeout(appElement, seconds: 0.25)

        var elementByWid: [CGWindowID: AXUIElement] = [:]
        var apiDisabled = false
        var appUnresponsive = false

        // 1. Read published AX windows (+ focused/main window) first so an unresponsive/frozen app
        // is detected immediately without burning extra timeouts on cached handles or remote tokens.
        let (winErr, axWindows) = AXUtilities.copyElementArray(appElement, attribute: kAXWindowsAttribute)
        if winErr == .apiDisabled {
            apiDisabled = true
        } else if winErr == .cannotComplete {
            appUnresponsive = true
        }
        for el in axWindows {
            if let wid = bridge.windowID(for: el), elementByWid[wid] == nil {
                elementByWid[wid] = el
            }
        }

        var focusedWid: CGWindowID?
        if !apiDisabled && !appUnresponsive {
            let (focusErr, focusedEl) = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute)
            if focusErr == .apiDisabled { apiDisabled = true }
            if focusErr == .cannotComplete { appUnresponsive = true }
            if let focusedEl, let wid = bridge.windowID(for: focusedEl) {
                if elementByWid[wid] == nil { elementByWid[wid] = focusedEl }
                if app.isActive { focusedWid = wid }
            }
        }

        if !apiDisabled && !appUnresponsive {
            let (mainErr, mainEl) = AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute)
            if mainErr == .apiDisabled { apiDisabled = true }
            if mainErr == .cannotComplete { appUnresponsive = true }
            if let mainEl, let wid = bridge.windowID(for: mainEl) {
                if elementByWid[wid] == nil { elementByWid[wid] = mainEl }
                if app.isActive && focusedWid == nil { focusedWid = wid }
            }
        }

        // 2. Reuse already-cached AX elements if still valid (skip when app is currently unresponsive).
        let wsWidSet = Set(wsRows.map(\.windowID))
        if !apiDisabled && !appUnresponsive {
            for (_, handle) in registry.handles(forPID: app.pid) {
                if let wid = handle.windowNumber, wsWidSet.contains(wid), elementByWid[wid] == nil {
                    AXUtilities.setTimeout(handle.element, seconds: 0.12)
                    if bridge.windowID(for: handle.element) == wid {
                        elementByWid[wid] = handle.element
                    }
                }
            }
        }

        // 3. Fill in other-Space / hidden-App windows via _AXUIElementCreateWithRemoteToken.
        // Skip window IDs currently in temporary unresolvable cooldown.
        let missingWids = wsWidSet.subtracting(elementByWid.keys).filter { wid in
            !exhaustedUnresolvableIDs.contains(WindowID(UInt64(wid)))
        }
        var nextCursor: UInt64?
        var didCompleteCleanSweep = !apiDisabled && !appUnresponsive
        if !missingWids.isEmpty && !apiDisabled && !appUnresponsive {
            let scan = bridge.resolveMissingAXElements(
                pid: app.pid,
                missingWindowIDs: missingWids,
                startElementID: startCursor,
                timeBudgetSeconds: 0.25
            )
            nextCursor = scan.nextElementID
            if scan.apiDisabled { apiDisabled = true }
            if scan.appUnresponsive { appUnresponsive = true }
            didCompleteCleanSweep = scan.didCompleteCleanSweep
            for (wid, el) in scan.found {
                elementByWid[wid] = el
            }
        }

        // Build WindowMetadata for every row in wsRows (plus any extra minimized AXWindow reported by the app).
        let wsRowByWid = Dictionary(uniqueKeysWithValues: wsRows.map { ($0.windowID, $0) })
        var orderedWidsToEmit = wsRows.map(\.windowID)

        for (wid, el) in elementByWid where wsRowByWid[wid] == nil {
            AXUtilities.setTimeout(el, seconds: 0.12)
            if AXUtilities.copyBool(el, attribute: kAXMinimizedAttribute) == true {
                orderedWidsToEmit.append(wid)
            }
        }

        var resolvedWindows: [WindowMetadata] = []
        var resolvedElements: [(WindowID, AXUIElement)] = []
        var unresolvedCandidates: [UnresolvedCandidate] = []
        var focusedWindowID: WindowID?

        for wid in orderedWidsToEmit {
            let windowID = WindowID(UInt64(wid))
            let row = wsRowByWid[wid]
            let spaceIDs = row?.spaceIDs ?? (bridge.spaces(for: wid) ?? [])
            let spaceLocation = mapSpaceClassification(spaces.classify(spaceIDs: spaceIDs))
            let isFullscreen: Bool
            if case .fullscreen = spaceLocation { isFullscreen = true } else { isFullscreen = false }

            guard let el = elementByWid[wid] else {
                unresolvedCandidates.append(UnresolvedCandidate(
                    windowID: windowID,
                    windowNumber: UInt32(wid),
                    spaceLocation: spaceLocation,
                    isFullscreen: isFullscreen,
                    isMinimized: row?.isMinimizedTag ?? false,
                    isAppHidden: row?.isHiddenAppTag ?? false,
                    frame: cgBoundsByWid[wid],
                    hasWSRow: row != nil
                ))
                continue
            }

            AXUtilities.setTimeout(el, seconds: 0.15)

            let role = AXUtilities.copyString(el, attribute: kAXRoleAttribute)
            guard role == kAXWindowRole else { continue }

            let subrole = AXUtilities.copyString(el, attribute: kAXSubroleAttribute)
            if let subrole, !subrole.isEmpty, !WindowFilter.allowedSubroles.contains(subrole) {
                continue
            }

            let title = AXUtilities.copyString(el, attribute: kAXTitleAttribute) ?? ""
            let axMinimized = AXUtilities.copyBool(el, attribute: kAXMinimizedAttribute)
            let isMinimized = axMinimized ?? (row?.isMinimizedTag ?? false)
            let isAppHidden = app.isHidden || (row?.isHiddenAppTag ?? false)

            let frame: WindowRect
            if let cgRect = cgBoundsByWid[wid] {
                frame = cgRect
            } else if isMinimized || isAppHidden {
                frame = .zero
            } else {
                let origin = AXUtilities.copyCGPoint(el, attribute: kAXPositionAttribute) ?? .zero
                let size = AXUtilities.copyCGSize(el, attribute: kAXSizeAttribute) ?? .zero
                frame = WindowRect(
                    x: Double(origin.x),
                    y: Double(origin.y),
                    width: Double(size.width),
                    height: Double(size.height)
                )
            }

            let metadata = WindowMetadata(
                id: windowID,
                windowNumber: UInt32(wid),
                pid: app.pid,
                bundleIdentifier: app.bundleIdentifier,
                appName: app.localizedName,
                title: title,
                role: role,
                subrole: subrole,
                isMinimized: isMinimized,
                isFullScreen: isFullscreen,
                frame: frame,
                isOnCurrentSpace: spaceLocation.isOnCurrentSpace,
                isAppHidden: isAppHidden,
                spaceLocation: spaceLocation,
                isProvisional: false
            )

            resolvedWindows.append(metadata)
            resolvedElements.append((windowID, el))

            if let focusedWid, focusedWid == wid && WindowFilter.shouldInclude(metadata, config: filterConfig) {
                focusedWindowID = windowID
            }
        }

        let observedWSWindowIDs = Set(wsRows.map { WindowID(UInt64($0.windowID)) })
        return PerAppResult(
            pid: app.pid,
            resolvedWindows: resolvedWindows,
            resolvedElements: resolvedElements,
            unresolvedCandidates: unresolvedCandidates,
            observedWSWindowIDs: observedWSWindowIDs,
            focusedID: focusedWindowID,
            nextCursor: nextCursor,
            apiDisabled: apiDisabled,
            appUnresponsive: appUnresponsive,
            didCompleteCleanSweep: didCompleteCleanSweep
        )
    }

    private static let unresponsiveContinuationBackoff: [TimeInterval] = [0.5, 1.0, 2.0, 3.5]

    private func scheduleProbeContinuation(
        pid: pid_t,
        unresolvedIDs: Set<WindowID>,
        appUnresponsive: Bool
    ) {
        guard isRunning, !unresolvedIDs.isEmpty else { return }
        var state = probeContinuations[pid] ?? ProbeContinuationState()
        // If new unresolved window IDs appeared for this app, reset its round counter.
        if !unresolvedIDs.isSubset(of: state.trackedWindowIDs) {
            state.roundsUsed = 0
            state.trackedWindowIDs = unresolvedIDs
        }
        guard state.roundsUsed < Self.maxProbeContinuationRounds else { return }
        if state.workItem != nil {
            probeContinuations[pid] = state
            return
        }

        let roundIndex = state.roundsUsed
        state.roundsUsed += 1
        let delay: TimeInterval = appUnresponsive
            ? Self.unresponsiveContinuationBackoff[min(roundIndex, Self.unresponsiveContinuationBackoff.count - 1)]
            : Self.probeContinuationDelay
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.probeContinuations[pid]?.workItem = nil
            guard let app = self.currentAppSnapshot(forPID: pid) else {
                self.probeContinuations.removeValue(forKey: pid)
                return
            }
            self.runAsyncContinuationProbe(for: app)
        }
        state.workItem = item
        probeContinuations[pid] = state
        workQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Runs continuation probing off the serial `workQueue` so slow apps never stall
    /// window events or other apps' continuation rounds.
    private func runAsyncContinuationProbe(for app: AppSnapshot) {
        guard bridge.isFullModeAvailable,
              let spaces = bridge.managedSpaces(),
              let wsRows = bridge.allSpaceWindowRows(spaces: spaces)
        else {
            return
        }

        let pidRows = wsRows.filter { row in
            row.pid == app.pid && row.level == 0 && row.parentWindowID == 0 && row.isDocumentSurface
                && (row.isOrderedIn || row.isMinimizedTag || row.isHiddenAppTag || row.hasManagedDocumentTag || app.isHidden)
        }
        let cgBounds = captureAllCGWindowBounds()
        let filterConfigSnapshot = store.filterConfig
        let exhaustedSnapshot = provisionalTracker.activeExhaustedIDs(at: CFAbsoluteTimeGetCurrent())
        let savedCursor = remoteTokenCursors[app.pid] ?? 0
        let passGeneration = fullModePassGeneration

        resolveQueue.async { [weak self] in
            guard let self else { return }
            let res = self.resolveAppWindowsFullMode(
                app: app,
                wsRows: pidRows,
                spaces: spaces,
                cgBoundsByWid: cgBounds,
                exhaustedUnresolvableIDs: exhaustedSnapshot,
                filterConfig: filterConfigSnapshot,
                startCursor: savedCursor
            )
            self.workQueue.async { [weak self] in
                self?.applyLatePerAppResult(res, app: app, generation: passGeneration)
            }
        }
    }

    private func cancelProbeContinuation(pid: pid_t) {
        if let state = probeContinuations.removeValue(forKey: pid) {
            state.workItem?.cancel()
        }
    }

    // MARK: - Public-API Fallback Reconciliation

    private func performPublicFallbackReconcile(apps: [AppSnapshot], isInitialSeed: Bool) {
        fullModePassGeneration &+= 1
        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var usedZIndices = Set<Int>()
        var allMetadata: [WindowMetadata] = []
        var zSortable: [(WindowID, Int)] = []
        var activeFocusedID: WindowID?

        for app in apps {
            attachObserverIfNeeded(pid: app.pid)
            let (windows, focusedID) = enumerateWindowsFallback(
                for: app,
                spaceSnapshot: spaceSnapshot,
                usedZIndices: &usedZIndices,
                zSortable: &zSortable
            )
            allMetadata.append(contentsOf: windows)
            if app.isActive, let focusedID {
                activeFocusedID = focusedID
            }
        }

        let zOrderedIDs = zSortable.sorted { $0.1 < $1.1 }.map(\.0)
        if isInitialSeed {
            store.seedInitialWindows(allMetadata, zOrderedIDs: zOrderedIDs)
            if let activeFocusedID {
                store.promoteToFront(activeFocusedID, isOwnerAppActive: true)
            }
        } else {
            store.reconcileAllWindows(allMetadata, zOrderedIDs: zOrderedIDs, focusedID: activeFocusedID)
        }

        let resolvedFallbackFocusedID = activeFocusedID
        snapshotLock.withLock { $0.activeFocusedWindowID = resolvedFallbackFocusedID }
        publishSnapshot()
    }

    // MARK: - App Lifecycle Handlers

    private func handleApplicationLaunched(_ app: AppSnapshot) {
        attachObserverIfNeeded(pid: app.pid)
        refreshSingleApp(app)
        publishSnapshot()

        workQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isRunning else { return }
            self.attachObserverIfNeeded(pid: app.pid)
            self.refreshSingleApp(app)
            self.publishSnapshot()
        }
    }

    private func handleApplicationTerminated(pid: pid_t) {
        cancelObserverRetry(pid: pid)
        cancelProbeContinuation(pid: pid)
        remoteTokenCursors.removeValue(forKey: pid)
        removeAppObserver(pid: pid)

        let removedIDs = Set(registry.handles(forPID: pid).keys).union(
            store.allTrackedIDs.filter { store.record(for: $0)?.pid == pid }
        )
        provisionalTracker.removeAll(windowIDs: removedIDs)
        registry.removeAll(forPID: pid)
        store.removeAllWindows(forPID: pid)

        snapshotLock.withLock { state in
            if let focused = state.activeFocusedWindowID, removedIDs.contains(focused) {
                state.activeFocusedWindowID = nil
            }
        }
        publishSnapshot()
    }

    private func handleApplicationActivated(_ app: AppSnapshot) {
        attachObserverIfNeeded(pid: app.pid)

        let appElement = AXUIElementCreateApplication(app.pid)
        AXUtilities.setTimeout(appElement)

        let (focusErr, focusedElement) = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute)
        if focusErr == .apiDisabled {
            onAccessibilityDisabled?()
            return
        }

        let targetWindow: AXUIElement?
        if let focusedElement {
            targetWindow = focusedElement
        } else {
            let (mainErr, mainElement) = AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute)
            if mainErr == .apiDisabled {
                onAccessibilityDisabled?()
                return
            }
            targetWindow = mainElement
        }

        if let targetWindow,
           let metadata = buildSingleWindowMetadata(for: targetWindow, app: app)
        {
            provisionalTracker.markResolved(metadata.id)
            subscribeWindowNotifications(pid: app.pid, windowID: metadata.id, element: targetWindow)
            store.upsert(metadata, promoteToFront: true)
            let isIncluded = WindowFilter.shouldInclude(metadata, config: store.filterConfig)
            snapshotLock.withLock { $0.activeFocusedWindowID = isIncluded ? metadata.id : nil }
            publishSnapshot()
            return
        }

        // Activated app has no standard focused window (e.g. Finder desktop wallpaper).
        snapshotLock.withLock { $0.activeFocusedWindowID = nil }
        refreshSingleApp(app)
        publishSnapshot()
    }

    private func refreshSingleApp(_ app: AppSnapshot) {
        if bridge.isFullModeAvailable,
           let spaces = bridge.managedSpaces(),
           let wsRows = bridge.allSpaceWindowRows(spaces: spaces)
        {
            let pidRows = wsRows.filter { row in
                row.pid == app.pid && row.level == 0 && row.parentWindowID == 0 && row.isDocumentSurface
                    && (row.isOrderedIn || row.isMinimizedTag || row.isHiddenAppTag || row.hasManagedDocumentTag || app.isHidden)
            }
            let cgBounds = captureAllCGWindowBounds()
            var priorRecords: [WindowID: WindowMetadata] = [:]
            for id in store.allTrackedIDs {
                if let rec = store.record(for: id), rec.pid == app.pid {
                    priorRecords[id] = rec
                }
            }
            let now = CFAbsoluteTimeGetCurrent()
            let res = resolveAppWindowsFullMode(
                app: app,
                wsRows: pidRows,
                spaces: spaces,
                cgBoundsByWid: cgBounds,
                exhaustedUnresolvableIDs: provisionalTracker.activeExhaustedIDs(at: now),
                filterConfig: store.filterConfig,
                startCursor: remoteTokenCursors[app.pid] ?? 0
            )
            if let cursor = res.nextCursor { remoteTokenCursors[app.pid] = cursor }
            if res.apiDisabled { onAccessibilityDisabled?() }

            let (finalWindows, continuationIDs) = finalizePerAppWindows(
                result: res,
                app: app,
                priorRecords: priorRecords,
                now: now
            )
            if !continuationIDs.isEmpty {
                scheduleProbeContinuation(
                    pid: app.pid,
                    unresolvedIDs: continuationIDs,
                    appUnresponsive: res.appUnresponsive
                )
            } else {
                cancelProbeContinuation(pid: app.pid)
            }

            let incomingIDs = Set(finalWindows.map(\.id))
            for (oldID, handle) in registry.handles(forPID: app.pid) where !incomingIDs.contains(oldID) {
                unsubscribeWindowNotifications(pid: app.pid, windowID: oldID, element: handle.element)
                registry.remove(id: oldID)
            }
            for (wid, el) in res.resolvedElements {
                if let rawWid = UInt32(exactly: wid.rawValue) {
                    registry.register(element: el, pid: app.pid, windowNumber: CGWindowID(rawWid))
                }
                subscribeWindowNotifications(pid: app.pid, windowID: wid, element: el)
            }
            store.reconcileAppWindows(pid: app.pid, windows: finalWindows, focusedID: app.isActive ? res.focusedID : nil)
            if app.isActive {
                snapshotLock.withLock { $0.activeFocusedWindowID = res.focusedID }
            }
            return
        }

        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var usedZIndices = Set<Int>()
        var zSortable: [(WindowID, Int)] = []
        let (windows, focusedID) = enumerateWindowsFallback(
            for: app,
            spaceSnapshot: spaceSnapshot,
            usedZIndices: &usedZIndices,
            zSortable: &zSortable
        )
        store.reconcileAppWindows(pid: app.pid, windows: windows, focusedID: app.isActive ? focusedID : nil)
        if app.isActive {
            snapshotLock.withLock { $0.activeFocusedWindowID = focusedID }
        }
    }

    private func buildSingleWindowMetadata(for windowElement: AXUIElement, app: AppSnapshot) -> WindowMetadata? {
        AXUtilities.setTimeout(windowElement)

        let role = AXUtilities.copyString(windowElement, attribute: kAXRoleAttribute)
        guard role == kAXWindowRole else { return nil }

        let subrole = AXUtilities.copyString(windowElement, attribute: kAXSubroleAttribute)
        if let subrole, !subrole.isEmpty, !WindowFilter.allowedSubroles.contains(subrole) {
            return nil
        }

        let title = AXUtilities.copyString(windowElement, attribute: kAXTitleAttribute) ?? ""
        let isMinimized = AXUtilities.copyBool(windowElement, attribute: kAXMinimizedAttribute) ?? false

        if bridge.isFullModeAvailable, let wid = bridge.windowID(for: windowElement) {
            let windowID = registry.register(element: windowElement, pid: app.pid, windowNumber: wid)
            let spaceLocation: WindowSpaceLocation
            if let spaces = bridge.managedSpaces(), let sids = bridge.spaces(for: wid) {
                spaceLocation = mapSpaceClassification(spaces.classify(spaceIDs: sids))
            } else {
                spaceLocation = .currentDesktop
            }
            let frame: WindowRect
            if isMinimized || app.isHidden {
                frame = .zero
            } else {
                let origin = AXUtilities.copyCGPoint(windowElement, attribute: kAXPositionAttribute) ?? .zero
                let size = AXUtilities.copyCGSize(windowElement, attribute: kAXSizeAttribute) ?? .zero
                frame = WindowRect(x: Double(origin.x), y: Double(origin.y), width: Double(size.width), height: Double(size.height))
            }
            let isFullscreen: Bool
            if case .fullscreen = spaceLocation { isFullscreen = true } else { isFullscreen = false }

            return WindowMetadata(
                id: windowID,
                windowNumber: UInt32(wid),
                pid: app.pid,
                bundleIdentifier: app.bundleIdentifier,
                appName: app.localizedName,
                title: title,
                role: role,
                subrole: subrole,
                isMinimized: isMinimized,
                isFullScreen: isFullscreen,
                frame: frame,
                isOnCurrentSpace: spaceLocation.isOnCurrentSpace,
                isAppHidden: app.isHidden,
                spaceLocation: spaceLocation
            )
        }

        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var used = Set<Int>()
        var zSortable: [(WindowID, Int)] = []
        return buildFallbackMetadata(
            for: windowElement,
            app: app,
            spaceSnapshot: spaceSnapshot,
            usedZIndices: &used,
            zSortable: &zSortable
        )
    }

    // MARK: - Fallback Window Enumeration

    private func enumerateWindowsFallback(
        for app: AppSnapshot,
        spaceSnapshot: CGWindowSpaceSnapshot,
        usedZIndices: inout Set<Int>,
        zSortable: inout [(WindowID, Int)]
    ) -> ([WindowMetadata], WindowID?) {
        let appElement = AXUIElementCreateApplication(app.pid)
        AXUtilities.setTimeout(appElement)

        let (err, axWindows) = AXUtilities.copyElementArray(appElement, attribute: kAXWindowsAttribute)
        if err == .apiDisabled {
            onAccessibilityDisabled?()
            return ([], nil)
        }
        guard err == .success else { return ([], nil) }

        var focusedElement: AXUIElement?
        if app.isActive {
            let (_, focused) = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute)
            focusedElement = focused ?? AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute).1
        }

        var results: [WindowMetadata] = []
        var focusedID: WindowID?

        for windowElement in axWindows {
            if let metadata = buildFallbackMetadata(
                for: windowElement,
                app: app,
                spaceSnapshot: spaceSnapshot,
                usedZIndices: &usedZIndices,
                zSortable: &zSortable
            ) {
                subscribeWindowNotifications(pid: app.pid, windowID: metadata.id, element: windowElement)
                results.append(metadata)
                if let focusedElement, CFEqual(windowElement, focusedElement) {
                    focusedID = metadata.id
                }
            }
        }
        return (results, focusedID)
    }

    private func buildFallbackMetadata(
        for windowElement: AXUIElement,
        app: AppSnapshot,
        spaceSnapshot: CGWindowSpaceSnapshot,
        usedZIndices: inout Set<Int>,
        zSortable: inout [(WindowID, Int)]
    ) -> WindowMetadata? {
        AXUtilities.setTimeout(windowElement)

        let role = AXUtilities.copyString(windowElement, attribute: kAXRoleAttribute)
        guard role == kAXWindowRole else { return nil }

        let subrole = AXUtilities.copyString(windowElement, attribute: kAXSubroleAttribute)
        if let subrole, !subrole.isEmpty, !WindowFilter.allowedSubroles.contains(subrole) {
            return nil
        }

        let title = AXUtilities.copyString(windowElement, attribute: kAXTitleAttribute) ?? ""
        let isMinimized = AXUtilities.copyBool(windowElement, attribute: kAXMinimizedAttribute) ?? false

        let frame: WindowRect
        if isMinimized {
            frame = .zero
        } else {
            let origin = AXUtilities.copyCGPoint(windowElement, attribute: kAXPositionAttribute) ?? .zero
            let size = AXUtilities.copyCGSize(windowElement, attribute: kAXSizeAttribute) ?? .zero
            frame = WindowRect(
                x: Double(origin.x),
                y: Double(origin.y),
                width: Double(size.width),
                height: Double(size.height)
            )
        }

        let id = registry.id(for: windowElement, pid: app.pid)
        let isOnCurrentSpace: Bool
        if isMinimized {
            isOnCurrentSpace = false
        } else if let zIndex = spaceSnapshot.matchOnScreenZIndex(
            pid: app.pid,
            frame: frame,
            usedZIndices: &usedZIndices
        ) {
            isOnCurrentSpace = true
            zSortable.append((id, zIndex))
        } else {
            isOnCurrentSpace = false
        }

        return WindowMetadata(
            id: id,
            windowNumber: nil,
            pid: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            appName: app.localizedName,
            title: title,
            role: role,
            subrole: subrole,
            isMinimized: isMinimized,
            isFullScreen: false,
            frame: frame,
            isOnCurrentSpace: isOnCurrentSpace,
            isAppHidden: app.isHidden,
            spaceLocation: .currentDesktop
        )
    }

    // MARK: - Layer 1 & Layer 2 AXObserver Subscriptions (with Backoff Retry)

    private func attachObserverIfNeeded(pid: pid_t) {
        if let existing = appObservers[pid], existing.isAppSubscribed {
            return
        }

        let entry: AppObserverEntry
        if let existing = appObservers[pid] {
            entry = existing
        } else {
            var observerRef: AXObserver?
            let createErr = AXObserverCreate(pid, axObserverCallback, &observerRef)
            if createErr == .apiDisabled {
                onAccessibilityDisabled?()
                return
            }
            guard createErr == .success, let observer = observerRef else {
                scheduleObserverRetry(pid: pid)
                return
            }

            let context = AXObserverContext(pid: pid, monitor: self)
            entry = AppObserverEntry(observer: observer, context: context)
            appObservers[pid] = entry

            let source = AXObserverGetRunLoopSource(observer)
            nonisolated(unsafe) let unsafeSource = source
            observerThread.perform {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), unsafeSource, .defaultMode)
            }
        }

        let refcon = Unmanaged.passUnretained(entry.context).toOpaque()
        let appElement = AXUIElementCreateApplication(pid)
        AXUtilities.setTimeout(appElement)

        var anyCoreSucceeded = false
        var sawTransientFailure = false
        var sawAPIDisabled = false

        for notification in Self.appNotifications {
            let err = AXObserverAddNotification(entry.observer, appElement, notification as CFString, refcon)
            switch err {
            case .success, .notificationAlreadyRegistered:
                if notification == kAXFocusedWindowChangedNotification || notification == kAXWindowCreatedNotification {
                    anyCoreSucceeded = true
                }
            case .apiDisabled:
                sawAPIDisabled = true
            case .cannotComplete, .invalidUIElement, .failure:
                sawTransientFailure = true
            default:
                break
            }
        }

        if sawAPIDisabled {
            onAccessibilityDisabled?()
            return
        }

        if anyCoreSucceeded && !sawTransientFailure {
            entry.isAppSubscribed = true
            cancelObserverRetry(pid: pid)
        } else {
            // Do NOT mark as subscribed when initial registration fails; retry with backoff.
            entry.isAppSubscribed = false
            scheduleObserverRetry(pid: pid)
        }
    }

    private func scheduleObserverRetry(pid: pid_t) {
        guard isRunning else { return }
        var state = observerRetries[pid] ?? RetryState()
        guard state.attempts < Self.retryBackoffDelays.count else { return }
        if state.workItem != nil { return }

        let delay = Self.retryBackoffDelays[state.attempts]
        state.attempts += 1

        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.observerRetries[pid]?.workItem = nil
            guard NSRunningApplication(processIdentifier: pid) != nil else {
                self.observerRetries.removeValue(forKey: pid)
                return
            }
            self.attachObserverIfNeeded(pid: pid)
        }
        state.workItem = item
        observerRetries[pid] = state
        workQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelObserverRetry(pid: pid_t) {
        if let state = observerRetries.removeValue(forKey: pid) {
            state.workItem?.cancel()
        }
    }

    /// Layer 2: Subscribe to per-window notifications (destroy, miniaturize, deminiaturize, title change)
    /// directly on each tracked window AXUIElement.
    private func subscribeWindowNotifications(pid: pid_t, windowID: WindowID, element: AXUIElement) {
        guard let entry = appObservers[pid] else { return }
        if let existing = entry.subscribedWindowElements[windowID], CFEqual(existing, element) {
            return
        }

        let refcon = Unmanaged.passUnretained(entry.context).toOpaque()
        var registeredAny = false
        for notification in Self.perWindowNotifications {
            let err = AXObserverAddNotification(entry.observer, element, notification as CFString, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                registeredAny = true
            }
        }
        if registeredAny {
            entry.subscribedWindowElements[windowID] = element
        }
    }

    private func unsubscribeWindowNotifications(pid: pid_t, windowID: WindowID, element: AXUIElement?) {
        guard let entry = appObservers[pid] else { return }
        let target = entry.subscribedWindowElements.removeValue(forKey: windowID) ?? element
        guard let target else { return }
        for notification in Self.perWindowNotifications {
            _ = AXObserverRemoveNotification(entry.observer, target, notification as CFString)
        }
    }

    private func removeAppObserver(pid: pid_t) {
        guard let entry = appObservers.removeValue(forKey: pid) else { return }
        let source = AXObserverGetRunLoopSource(entry.observer)
        nonisolated(unsafe) let unsafeSource = source
        observerThread.performSync {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), unsafeSource, .defaultMode)
        }
    }

    private func removeAllAppObservers() {
        let entries = Array(appObservers.values)
        appObservers.removeAll()
        guard !entries.isEmpty else { return }

        let sources = entries.map { AXObserverGetRunLoopSource($0.observer) }
        nonisolated(unsafe) let unsafeSources = sources
        observerThread.performSync {
            let rl = CFRunLoopGetCurrent()
            for source in unsafeSources {
                CFRunLoopRemoveSource(rl, source, .defaultMode)
            }
        }
    }

    // MARK: - AX Notification Handling

    fileprivate func enqueueAXEvent(pid: pid_t, element: AXUIElement, notification: String) {
        nonisolated(unsafe) let unsafeElement = element
        workQueue.async { [weak self] in
            self?.handleAXEvent(pid: pid, element: unsafeElement, notification: notification)
        }
    }

    private func resolveWindowID(for element: AXUIElement, pid: pid_t) -> WindowID? {
        if let existing = registry.existingID(for: element, pid: pid) {
            return existing
        }
        if bridge.isFullModeAvailable, let wid = bridge.windowID(for: element) {
            let candidate = WindowID(UInt64(wid))
            if store.record(for: candidate) != nil {
                return candidate
            }
        }
        return nil
    }

    private func handleAXEvent(pid: pid_t, element: AXUIElement, notification: String) {
        guard isRunning else { return }

        switch notification {
        case kAXUIElementDestroyedNotification:
            if let existingID = resolveWindowID(for: element, pid: pid) {
                unsubscribeWindowNotifications(pid: pid, windowID: existingID, element: element)
                store.removeWindow(existingID)
                registry.remove(id: existingID)
                snapshotLock.withLock { state in
                    if state.activeFocusedWindowID == existingID {
                        state.activeFocusedWindowID = nil
                    }
                }
                publishSnapshot()
            }

        case kAXTitleChangedNotification:
            if let existingID = resolveWindowID(for: element, pid: pid) {
                AXUtilities.setTimeout(element)
                if let newTitle = AXUtilities.copyString(element, attribute: kAXTitleAttribute) {
                    store.updateTitle(id: existingID, title: newTitle)
                    publishSnapshot()
                }
            }

        case kAXWindowMiniaturizedNotification:
            if let existingID = resolveWindowID(for: element, pid: pid) {
                store.updateMinimized(id: existingID, isMinimized: true)
                snapshotLock.withLock { state in
                    if state.activeFocusedWindowID == existingID {
                        state.activeFocusedWindowID = nil
                    }
                }
                publishSnapshot()
            } else if let app = currentAppSnapshot(forPID: pid) {
                refreshSingleApp(app)
                publishSnapshot()
            }

        case kAXWindowDeminiaturizedNotification:
            if let existingID = resolveWindowID(for: element, pid: pid) {
                store.updateMinimized(id: existingID, isMinimized: false)
                if let wid = store.record(for: existingID)?.windowNumber,
                   let spaces = bridge.managedSpaces(),
                   let sids = bridge.spaces(for: CGWindowID(wid))
                {
                    store.updateSpaceLocation(id: existingID, spaceLocation: mapSpaceClassification(spaces.classify(spaceIDs: sids)))
                }
                if let app = currentAppSnapshot(forPID: pid), app.isActive {
                    store.promoteToFront(existingID, isOwnerAppActive: true)
                    snapshotLock.withLock { $0.activeFocusedWindowID = existingID }
                }
                publishSnapshot()
            } else if let app = currentAppSnapshot(forPID: pid) {
                refreshSingleApp(app)
                publishSnapshot()
            }

        case kAXWindowCreatedNotification:
            guard let app = currentAppSnapshot(forPID: pid) else { return }
            if let metadata = buildSingleWindowMetadata(for: element, app: app) {
                provisionalTracker.markResolved(metadata.id)
                subscribeWindowNotifications(pid: pid, windowID: metadata.id, element: element)
                store.upsert(metadata, promoteToFront: app.isActive)
                if app.isActive && WindowFilter.shouldInclude(metadata, config: store.filterConfig) {
                    snapshotLock.withLock { $0.activeFocusedWindowID = metadata.id }
                }
                publishSnapshot()
            }

        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXApplicationActivatedNotification:
            guard let app = currentAppSnapshot(forPID: pid) else { return }
            // Known bug fix #1: ONLY promote focus changes when the owning app is genuinely active.
            guard app.isActive else { return }

            let windowElement: AXUIElement?
            AXUtilities.setTimeout(element)
            let role = AXUtilities.copyString(element, attribute: kAXRoleAttribute)
            if role == kAXWindowRole {
                windowElement = element
            } else {
                let appElement = AXUIElementCreateApplication(pid)
                AXUtilities.setTimeout(appElement)
                windowElement = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute).1
                    ?? AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute).1
            }

            guard let windowElement else {
                snapshotLock.withLock { $0.activeFocusedWindowID = nil }
                return
            }

            if let existingID = resolveWindowID(for: windowElement, pid: pid),
               let existingRecord = store.record(for: existingID)
            {
                subscribeWindowNotifications(pid: pid, windowID: existingID, element: windowElement)
                if !existingRecord.isMinimized {
                    store.promoteToFront(existingID, isOwnerAppActive: true)
                    let included = WindowFilter.shouldInclude(existingRecord, config: store.filterConfig)
                    snapshotLock.withLock { $0.activeFocusedWindowID = included ? existingID : nil }
                    publishSnapshot()
                }
            } else if let metadata = buildSingleWindowMetadata(for: windowElement, app: app) {
                provisionalTracker.markResolved(metadata.id)
                subscribeWindowNotifications(pid: pid, windowID: metadata.id, element: windowElement)
                store.upsert(metadata, promoteToFront: !metadata.isMinimized)
                let included = WindowFilter.shouldInclude(metadata, config: store.filterConfig)
                snapshotLock.withLock { $0.activeFocusedWindowID = included ? metadata.id : nil }
                publishSnapshot()
            }

        default:
            break
        }
    }

    // MARK: - Helpers

    private func captureAllCGWindowBounds() -> [CGWindowID: WindowRect] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return [:]
        }

        var result: [CGWindowID: WindowRect] = [:]
        result.reserveCapacity(rawList.count)
        for info in rawList {
            guard let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict)
            else { continue }
            result[CGWindowID(wid)] = WindowRect(
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                width: Double(rect.size.width),
                height: Double(rect.size.height)
            )
        }
        return result
    }

    private func mapSpaceClassification(_ classification: SpaceClassification) -> WindowSpaceLocation {
        switch classification {
        case .currentDesktop:
            return .currentDesktop
        case .otherDesktop(let index):
            return .otherDesktop(index)
        case .fullscreen(let isCurrent):
            return .fullscreen(isCurrent: isCurrent)
        }
    }

    private func currentAppSnapshot(forPID pid: pid_t) -> AppSnapshot? {
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular,
              pid != selfPID
        else { return nil }

        return AppSnapshot(
            pid: pid,
            bundleIdentifier: app.bundleIdentifier,
            localizedName: app.localizedName ?? "App",
            isHidden: app.isHidden,
            isActive: app.isActive
        )
    }

    private func publishSnapshot() {
        let ordered = store.orderedWindows()
        let changed = snapshotLock.withLock { state -> Bool in
            if state.items == ordered {
                return false
            }
            state.items = ordered
            return true
        }
        if changed {
            onWindowsChanged?(ordered)
        }
    }
}

private func axObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let context = Unmanaged<AXObserverContext>.fromOpaque(refcon).takeUnretainedValue()
    context.monitor?.enqueueAXEvent(
        pid: context.pid,
        element: element,
        notification: notification as String
    )
}
