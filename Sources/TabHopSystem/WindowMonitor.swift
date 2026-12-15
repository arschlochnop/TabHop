import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import TabHopCore
import TabHopPrivateAPI

/// Orchestrates 3-layer window tracking:
/// - Layer 1 & 2: `AppObserverManager` (app-level + per-window AX notifications with backoff retry)
/// - Layer 3: Non-blocking reconciliation via `WindowResolver` (fast AX pass) + `ProbeScheduler` (background remote-token probing)
/// - State: `WindowListStore`, `ProvisionalWindowTracker`, and `ReconcileCoalescer`
public final class WindowMonitor: @unchecked Sendable {
    private struct SnapshotState: @unchecked Sendable {
        var items: [WindowItem] = []
        var iconsByPID: [pid_t: NSImage] = [:]
        var activeFocusedWindowID: WindowID?
        /// Monotonically incremented whenever a real focus transition or optimistic switch occurs
        /// so a reconcile pass that started earlier cannot overwrite a newer focus or MRU head.
        var focusVersion: UInt64 = 0
    }

    private struct BatchCollectorState: @unchecked Sendable {
        var flushed = false
        var completed: [AppResolutionResult] = []
    }

    private struct ActivePassContext {
        let generation: UInt64
        let isInitialSeed: Bool
        let passTimestamp: TimeInterval
        let startFocusVersion: UInt64
        let apps: [AppSnapshot]
        let appsByPID: [pid_t: AppSnapshot]
        let rowsByPID: [pid_t: [WindowServerWindowRow]]
        let spaces: ManagedSpacesSnapshot
        let cgBoundsByWid: [CGWindowID: WindowRect]
        let zOrderByWid: [CGWindowID: Int]
        let liveBatchWindowIDs: Set<CGWindowID>
        let existingByPID: [pid_t: [WindowID: WindowMetadata]]
        var timeoutItem: DispatchWorkItem?
        var remainingLateCount: Int
        var onPassComplete: (() -> Void)?
    }

    private enum AppResultCommitMode {
        /// Collects resolved/merged windows for a single batch store update in `performFullModeReconcile`.
        case collectForBatch
        /// Immediately commits one app's windows to `store` and publishes an updated snapshot.
        case commitSingleApp
    }

    private struct AppliedAppOutcome {
        let windows: [WindowMetadata]
        let focusedID: WindowID?
        let observedWSWindowIDs: Set<WindowID>
        let probeWindowIDs: Set<WindowID>
    }

    public let registry = AXElementRegistry()
    public let bridge: any WindowServerBridge

    private let workQueue = DispatchQueue(label: "com.tabhop.window-monitor.work", qos: .userInitiated)
    private let resolveOperationQueue: OperationQueue
    private let observerManager: AppObserverManager
    private let resolver: WindowResolver
    private let probeScheduler: ProbeScheduler

    private let snapshotLock = OSAllocatedUnfairLock(initialState: SnapshotState())
    private let reconcileCoalescerLock = OSAllocatedUnfairLock(initialState: ReconcileCoalescer())

    private var store: WindowListStore
    private var runningRegularAppsByPID: [pid_t: RunningRegularApp] = [:]
    private var lastActivatedAtByPID: [pid_t: TimeInterval] = [:]
    private var probeTracker = ProbeCoverageTracker()
    private var fullModePassGeneration: UInt64 = 0
    private var activePass: ActivePassContext?
    private var destroyedDuringCurrentPass = Set<WindowID>()
    private var lastSpacesSnapshot: ManagedSpacesSnapshot?
    private var lastWSRowsByPID: [pid_t: [WindowServerWindowRow]] = [:]
    private var lastCGBoundsByWid: [CGWindowID: WindowRect] = [:]

    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private let runningLock = OSAllocatedUnfairLock(initialState: false)
    private var isRunning: Bool {
        get { runningLock.withLock { $0 } }
        set { runningLock.withLock { $0 = newValue } }
    }
    private let selfPID: pid_t = ProcessInfo.processInfo.processIdentifier

    public var onWindowsChanged: (@Sendable ([WindowItem]) -> Void)?
    public var onAccessibilityDisabled: (@Sendable (pid_t) -> Void)?
    public var onAccessibilityHealthy: (@Sendable () -> Void)?
    public var onFullModeAvailabilityChanged: (@Sendable (Bool) -> Void)?

    public init(
        bridge: (any WindowServerBridge)? = nil,
        filterConfig: WindowFilterConfig = WindowFilterConfig()
    ) {
        var config = filterConfig
        config.selfPID = ProcessInfo.processInfo.processIdentifier

        let availabilityCallbackLock = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
        if let bridge {
            self.bridge = bridge
        } else {
            self.bridge = PrivateWindowServerBridge { isAvailable in
                let callback = availabilityCallbackLock.withLock { $0 }
                callback?(isAvailable)
            }
        }

        let opQueue = OperationQueue()
        opQueue.name = "com.tabhop.window-monitor.resolve"
        opQueue.qualityOfService = .userInitiated
        opQueue.maxConcurrentOperationCount = 8
        self.resolveOperationQueue = opQueue

        let obsManager = AppObserverManager(workQueue: workQueue)
        self.observerManager = obsManager

        let winResolver = WindowResolver(bridge: self.bridge, registry: registry)
        self.resolver = winResolver

        let scheduler = ProbeScheduler(
            workQueue: workQueue,
            bridge: self.bridge,
            resolver: winResolver
        )
        self.probeScheduler = scheduler

        config.includeOtherSpaces = self.bridge.isFullModeAvailable
        config.includeHiddenApps = self.bridge.isFullModeAvailable
        self.store = WindowListStore(filterConfig: config)

        availabilityCallbackLock.withLock { slot in
            slot = { [weak self] isAvailable in
                guard let self else { return }
                self.workQueue.async { [weak self] in
                    guard let self else { return }
                    self.store.filterConfig.includeOtherSpaces = isAvailable
                    self.store.filterConfig.includeHiddenApps = isAvailable
                    self.publishSnapshot()
                }
                self.onFullModeAvailabilityChanged?(isAvailable)
            }
        }

        obsManager.onAXEvent = { [weak self] pid, element, notification in
            self?.handleAXEvent(pid: pid, element: element, notification: notification)
        }
        obsManager.onAPIDisabled = { [weak self] pid in
            self?.onAccessibilityDisabled?(pid)
        }
        obsManager.onAXHealthy = { [weak self] in
            self?.onAccessibilityHealthy?()
        }

        scheduler.onProbeCompleted = { [weak self] app, result in
            self?.handleProbeCompleted(app: app, result: result)
        }
    }

    public var isFullModeAvailable: Bool {
        bridge.isFullModeAvailable
    }

    public func currentWindows() -> [WindowItem] {
        snapshotLock.withLock { $0.items }
    }

    /// Returns the currently focused tracked window ID (if the frontmost app has a standard focused window).
    public func currentFocusedWindowID() -> WindowID? {
        snapshotLock.withLock { $0.activeFocusedWindowID }
    }

    public func icon(forPID pid: pid_t) -> NSImage? {
        snapshotLock.withLock { $0.iconsByPID[pid] }
    }

    public func updateFilterConfig(_ newConfig: WindowFilterConfig) {
        var prepared = newConfig
        prepared.selfPID = selfPID
        let immutableConfig = prepared
        workQueue.async { [weak self] in
            guard let self else { return }
            var applied = immutableConfig
            applied.includeOtherSpaces = self.bridge.isFullModeAvailable
            applied.includeHiddenApps = self.bridge.isFullModeAvailable
            self.store.filterConfig = applied
            self.publishSnapshot()
        }
    }

    /// Optimistically promotes the committed switch target so immediate rapid ⌥Tab presses
    /// reflect the newly chosen window before the async AX focus notification arrives.
    public func optimisticallyPromoteToFront(_ id: WindowID) {
        if id.isAppEntryID {
            let pid = Int32(bitPattern: UInt32(truncatingIfNeeded: id.rawValue))
            snapshotLock.withLock { state in
                state.activeFocusedWindowID = nil
                state.focusVersion &+= 1
            }
            workQueue.async { [weak self] in
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                self.lastActivatedAtByPID[pid] = now
                if let existing = self.runningRegularAppsByPID[pid] {
                    self.runningRegularAppsByPID[pid] = RunningRegularApp(
                        pid: existing.pid,
                        bundleIdentifier: existing.bundleIdentifier,
                        appName: existing.appName,
                        isHidden: false,
                        lastActivatedAt: now
                    )
                    self.publishSnapshot()
                }
            }
            return
        }

        snapshotLock.withLock { state in
            state.activeFocusedWindowID = id
            state.focusVersion &+= 1
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            self.store.promoteToFront(id, isOwnerAppActive: true)
            self.publishSnapshot()
        }
    }

    /// Non-blocking Layer 3 reconciliation triggered when the switcher panel opens.
    /// Coalesced synchronously before entering `workQueue` so rapid ⌥Tab or Space switches
    /// never pile up duplicate full reconciliations.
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
            self?.runCoalescedReconcilePass(apps: apps, isInitialSeed: isInitialSeed)
        }
    }

    private func runCoalescedReconcilePass(apps: [AppSnapshot], isInitialSeed: Bool) {
        guard isRunning else {
            reconcileCoalescerLock.withLock { $0.reset() }
            return
        }

        performReconcile(apps: apps, isInitialSeed: isInitialSeed) { [weak self] in
            guard let self else { return }
            let needsFollowUp = self.reconcileCoalescerLock.withLock { $0.completePass() }
            guard needsFollowUp && self.isRunning else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else {
                    self?.reconcileCoalescerLock.withLock { $0.reset() }
                    return
                }
                let nextApps = self.captureRunningRegularApps()
                self.workQueue.async { [weak self] in
                    self?.runCoalescedReconcilePass(apps: nextApps, isInitialSeed: false)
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
        observerManager.start()
        probeScheduler.start()
        subscribeWorkspaceNotifications()

        let fullMode = bridge.isFullModeAvailable
        onFullModeAvailabilityChanged?(fullMode)

        requestCoalescedReconcile(isInitialSeed: true)
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        reconcileCoalescerLock.withLock { $0.reset() }
        resolveOperationQueue.cancelAllOperations()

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
            activePass?.timeoutItem?.cancel()
            activePass = nil
            destroyedDuringCurrentPass.removeAll()
            fullModePassGeneration &+= 1
            probeScheduler.stop()
            probeTracker.reset()
            lastSpacesSnapshot = nil
            lastWSRowsByPID.removeAll()
            lastCGBoundsByWid.removeAll()
            observerManager.stopSync()
            registry.removeAll()
            runningRegularAppsByPID.removeAll()
            lastActivatedAtByPID.removeAll()
            store = WindowListStore(filterConfig: store.filterConfig)
        }

        snapshotLock.withLock { state in
            state.items = []
            state.iconsByPID.removeAll()
            state.activeFocusedWindowID = nil
        }
    }

    // MARK: - Workspace Notifications

    @MainActor
    private func captureRunningRegularApps() -> [AppSnapshot] {
        let existingIconPIDs = snapshotLock.withLock { Set($0.iconsByPID.keys) }
        var result: [AppSnapshot] = []
        var newIcons: [pid_t: NSImage] = [:]

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular else { continue }
            let pid = app.processIdentifier
            guard pid != selfPID else { continue }

            // Item 9: Fetch app.icon only once per PID (first sight or app launch),
            // avoiding repeated icon lookups on the main thread during every reconcile.
            if !existingIconPIDs.contains(pid), let icon = Self.resolveLiveIcon(for: app) {
                newIcons[pid] = icon
            }

            result.append(AppSnapshot(
                pid: pid,
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName ?? "App",
                isHidden: app.isHidden,
                isActive: app.isActive
            ))
        }

        if !newIcons.isEmpty {
            let capturedIcons = newIcons
            snapshotLock.withLock { state in
                for (pid, icon) in capturedIcons where state.iconsByPID[pid] == nil {
                    state.iconsByPID[pid] = icon
                }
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

            // Item 11a: Clear focused window record for non-regular apps AND when TabHop's own
            // Settings/Onboarding window activates (SwitcherPanel is non-activating and does not fire this).
            if app.activationPolicy != .regular || app.processIdentifier == self.selfPID {
                self.snapshotLock.withLock { state in
                    state.activeFocusedWindowID = nil
                    state.focusVersion &+= 1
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
                self.snapshotAndCacheIcon(for: app, forceRefreshIcon: true)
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
                if let existing = self.runningRegularAppsByPID[pid] {
                    self.runningRegularAppsByPID[pid] = RunningRegularApp(
                        pid: existing.pid,
                        bundleIdentifier: existing.bundleIdentifier,
                        appName: existing.appName,
                        isHidden: true,
                        lastActivatedAt: existing.lastActivatedAt
                    )
                }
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
                self.upsertRunningRegularApp(snapshot)
                self.publishSnapshot()
                self.refreshSingleAppAsync(snapshot)
            }
        }

        let spaceToken = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.workQueue.async { [weak self] in
                self?.probeTracker.relaxCooldowns(at: CFAbsoluteTimeGetCurrent())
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
                self?.probeTracker.relaxCooldowns(at: CFAbsoluteTimeGetCurrent())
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
    private static func resolveLiveIcon(for app: NSRunningApplication) -> NSImage? {
        if let bundleURL = app.bundleURL,
           !FileManager.default.fileExists(atPath: bundleURL.path),
           let bundleID = app.bundleIdentifier,
           let liveURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        {
            return NSWorkspace.shared.icon(forFile: liveURL.path)
        }
        return app.icon
    }

    @MainActor
    private func snapshotAndCacheIcon(for app: NSRunningApplication, forceRefreshIcon: Bool = false) -> AppSnapshot {
        let pid = app.processIdentifier
        let needsIcon = forceRefreshIcon || snapshotLock.withLock { $0.iconsByPID[pid] == nil }
        if needsIcon, let icon = Self.resolveLiveIcon(for: app) {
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

    // MARK: - Reconciliation (Non-blocking Full Mode vs Public Fallback)

    private func performReconcile(
        apps: [AppSnapshot],
        isInitialSeed: Bool,
        onPassComplete: @escaping () -> Void
    ) {
        syncRunningRegularApps(apps)

        if bridge.hasRequiredSymbols {
            if let spaces = bridge.managedSpaces(),
               let wsRows = bridge.allSpaceWindowRows(spaces: spaces)
            {
                if !store.filterConfig.includeOtherSpaces || !store.filterConfig.includeHiddenApps {
                    store.filterConfig.includeOtherSpaces = true
                    store.filterConfig.includeHiddenApps = true
                }
                startNonBlockingFullModeReconcile(
                    apps: apps,
                    spaces: spaces,
                    wsRows: wsRows,
                    isInitialSeed: isInitialSeed,
                    onPassComplete: onPassComplete
                )
                return
            }

            // Transient sleep/display hiccup below degradation threshold: preserve existing snapshot.
            if bridge.isFullModeAvailable && !isInitialSeed {
                onPassComplete()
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
        onPassComplete()
    }

    /// Stage 1 Item 3: Two-phase, non-blocking reconciliation.
    /// Phase 1 runs fast per-app AX resolution (no probing) on `resolveOperationQueue` and finishes via
    /// `group.notify(queue: workQueue)` + a timeout `DispatchWorkItem`, so `workQueue` is NEVER blocked.
    /// Phase 2 delegates unresolved handles to `ProbeScheduler` in the background.
    private func startNonBlockingFullModeReconcile(
        apps: [AppSnapshot],
        spaces: ManagedSpacesSnapshot,
        wsRows: [WindowServerWindowRow],
        isInitialSeed: Bool,
        onPassComplete: @escaping () -> Void
    ) {
        activePass?.timeoutItem?.cancel()
        fullModePassGeneration &+= 1
        let passGeneration = fullModePassGeneration
        let passTimestamp = CFAbsoluteTimeGetCurrent()
        let startFocusVersion = snapshotLock.withLock { $0.focusVersion }
        destroyedDuringCurrentPass.removeAll()

        let appsByPID = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let cgBoundsByWid = captureAllCGWindowBounds()
        let liveBatchWindowIDs = Set(cgBoundsByWid.keys)

        // Ensure app-level AXObservers are attached (with backoff retry on transient failures).
        for app in apps {
            observerManager.attachObserverIfNeeded(pid: app.pid)
        }

        // Single shared candidate filter (Item 2a).
        let minSize = store.filterConfig.minimumWindowSize
        var rowsByPID: [pid_t: [WindowServerWindowRow]] = [:]
        var zOrderByWid: [CGWindowID: Int] = [:]
        for app in apps {
            let filtered = WindowResolver.filterCandidateRows(
                wsRows,
                for: app,
                cgBoundsByWid: cgBoundsByWid,
                minimumWindowSize: minSize
            )
            if !filtered.isEmpty {
                rowsByPID[app.pid] = filtered
                for row in filtered where zOrderByWid[row.windowID] == nil {
                    zOrderByWid[row.windowID] = row.zIndex
                }
            }
        }

        // Cache latest WindowServer metadata for ProbeScheduler handoffs.
        lastSpacesSnapshot = spaces
        lastWSRowsByPID = rowsByPID
        lastCGBoundsByWid = cgBoundsByWid

        // Snapshot existing records per PID so unresolved/timed-out apps keep prior metadata & MRU.
        var existingByPID: [pid_t: [WindowID: WindowMetadata]] = [:]
        for id in store.allTrackedIDs {
            if let rec = store.record(for: id) {
                existingByPID[rec.pid, default: [:]][id] = rec
            }
        }

        let filterConfigSnapshot = store.filterConfig
        let batchLock = OSAllocatedUnfairLock(initialState: BatchCollectorState())
        let group = DispatchGroup()
        let waitCap: TimeInterval = isInitialSeed ? 0.9 : 0.6

        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, self.activePass?.generation == passGeneration else { return }
            self.flushFullModeReconcileBatch(generation: passGeneration, batchLock: batchLock)
        }

        activePass = ActivePassContext(
            generation: passGeneration,
            isInitialSeed: isInitialSeed,
            passTimestamp: passTimestamp,
            startFocusVersion: startFocusVersion,
            apps: apps,
            appsByPID: appsByPID,
            rowsByPID: rowsByPID,
            spaces: spaces,
            cgBoundsByWid: cgBoundsByWid,
            zOrderByWid: zOrderByWid,
            liveBatchWindowIDs: liveBatchWindowIDs,
            existingByPID: existingByPID,
            timeoutItem: timeoutItem,
            remainingLateCount: apps.count,
            onPassComplete: onPassComplete
        )

        if apps.isEmpty {
            flushFullModeReconcileBatch(generation: passGeneration, batchLock: batchLock)
            return
        }

        for app in apps {
            let pidRows = rowsByPID[app.pid] ?? []
            group.enter()
            let op = BlockOperation { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let resolved = self.resolver.resolveFast(
                    app: app,
                    wsRows: pidRows,
                    spaces: spaces,
                    cgBoundsByWid: cgBoundsByWid,
                    filterConfig: filterConfigSnapshot
                )
                let deliveredToBatch = batchLock.withLock { state -> Bool in
                    if state.flushed {
                        return false
                    }
                    state.completed.append(resolved)
                    return true
                }
                if !deliveredToBatch {
                    self.workQueue.async { [weak self] in
                        self?.handleLateFullModeResult(resolved, app: app, generation: passGeneration)
                    }
                }
            }
            resolveOperationQueue.addOperation(op)
        }

        // Flush when all fast-pass tasks finish, or at `waitCap` if a slow/hung app is still pending.
        workQueue.asyncAfter(deadline: .now() + waitCap, execute: timeoutItem)
        group.notify(queue: workQueue) { [weak self] in
            guard let self, self.isRunning, self.activePass?.generation == passGeneration else { return }
            self.flushFullModeReconcileBatch(generation: passGeneration, batchLock: batchLock)
        }
    }

    private func flushFullModeReconcileBatch(
        generation: UInt64,
        batchLock: OSAllocatedUnfairLock<BatchCollectorState>
    ) {
        guard var pass = activePass, pass.generation == generation else { return }

        let (alreadyFlushed, perAppResults) = batchLock.withLock { state -> (Bool, [AppResolutionResult]) in
            if state.flushed {
                return (true, [])
            }
            state.flushed = true
            return (false, state.completed)
        }
        guard !alreadyFlushed else { return }

        pass.timeoutItem?.cancel()
        pass.timeoutItem = nil
        let completedPIDs = Set(perAppResults.map(\.pid))
        pass.remainingLateCount = max(0, pass.apps.count - completedPIDs.count)

        var allMetadata: [WindowMetadata] = []
        var liveWindowIDs = Set<WindowID>()
        var observedWSIDs = Set<WindowID>()
        var activeFocusedID: WindowID?

        let destroyedSnapshot = destroyedDuringCurrentPass
        for res in perAppResults {
            guard let app = pass.appsByPID[res.pid] else { continue }
            let outcome = applyAppResult(
                res,
                app: app,
                priorRecordsOverride: pass.existingByPID[res.pid] ?? [:],
                liveWindowIDs: pass.liveBatchWindowIDs,
                destroyedWindowIDs: destroyedSnapshot,
                now: pass.passTimestamp,
                spacesForProbe: pass.spaces,
                wsRowsForProbe: pass.rowsByPID[res.pid] ?? [],
                cgBoundsForProbe: pass.cgBoundsByWid,
                commitMode: .collectForBatch
            )
            observedWSIDs.formUnion(outcome.observedWSWindowIDs)
            for meta in outcome.windows {
                liveWindowIDs.insert(meta.id)
            }
            allMetadata.append(contentsOf: outcome.windows)
            if let f = outcome.focusedID {
                activeFocusedID = f
            }
        }

        // Preserve existing tracked windows for any slow/hung app still in flight past waitCap
        // (excluding any window destroyed during this pass).
        let allAppsCompleted = (pass.remainingLateCount == 0)
        for app in pass.apps where !completedPIDs.contains(app.pid) {
            if let prior = pass.existingByPID[app.pid] {
                for (id, meta) in prior where !destroyedSnapshot.contains(id) {
                    allMetadata.append(meta)
                    liveWindowIDs.insert(id)
                }
            }
        }

        if allAppsCompleted {
            var keepForTracker = observedWSIDs
            keepForTracker.formUnion(liveWindowIDs)
            probeTracker.pruneVanished(keeping: keepForTracker)
            destroyedDuringCurrentPass.removeAll()
        }

        // Clean up vanished windows from registry & per-window AX subscriptions.
        let previouslyTracked = store.allTrackedIDs
        for vanishedID in previouslyTracked where !liveWindowIDs.contains(vanishedID) {
            if let handle = registry.element(for: vanishedID) {
                observerManager.unsubscribeWindowNotifications(
                    pid: handle.pid,
                    windowID: vanishedID,
                    element: handle.element
                )
            }
            registry.remove(id: vanishedID)
        }

        let zOrderedIDs = allMetadata
            .sorted { lhs, rhs in
                let lz = lhs.windowNumber.flatMap { pass.zOrderByWid[CGWindowID($0)] } ?? Int.max
                let rz = rhs.windowNumber.flatMap { pass.zOrderByWid[CGWindowID($0)] } ?? Int.max
                return lz < rz
            }
            .map(\.id)

        // Item 11b: Only overwrite focus & MRU head if no newer focus change or user switch
        // happened while this reconcile pass was in flight.
        let passStartFocusVersion = pass.startFocusVersion
        let focusUnchanged = snapshotLock.withLock { $0.focusVersion == passStartFocusVersion }
        let appliedFocusedID = focusUnchanged ? activeFocusedID : nil

        if pass.isInitialSeed {
            store.seedInitialWindows(allMetadata, zOrderedIDs: zOrderedIDs)
            if let appliedFocusedID {
                store.promoteToFront(appliedFocusedID, isOwnerAppActive: true)
            }
        } else {
            store.reconcileAllWindows(allMetadata, zOrderedIDs: zOrderedIDs, focusedID: appliedFocusedID)
        }

        if focusUnchanged {
            let resolvedFocusedID = activeFocusedID
            snapshotLock.withLock { state in
                if state.focusVersion == passStartFocusVersion {
                    state.activeFocusedWindowID = resolvedFocusedID
                }
            }
        }
        publishSnapshot()

        let completion = pass.onPassComplete
        pass.onPassComplete = nil
        if allAppsCompleted {
            activePass = nil
        } else {
            activePass = pass
        }
        completion?()
    }

    private func handleLateFullModeResult(
        _ result: AppResolutionResult,
        app: AppSnapshot,
        generation: UInt64
    ) {
        guard isRunning, generation == fullModePassGeneration else { return }

        let spacesForProbe = activePass?.spaces ?? lastSpacesSnapshot
        let wsRowsForProbe = activePass?.rowsByPID[app.pid] ?? lastWSRowsByPID[app.pid] ?? []
        let cgBoundsForProbe = activePass?.cgBoundsByWid ?? lastCGBoundsByWid

        _ = applyAppResult(
            result,
            app: app,
            priorRecordsOverride: nil,
            liveWindowIDs: nil,
            destroyedWindowIDs: destroyedDuringCurrentPass,
            now: CFAbsoluteTimeGetCurrent(),
            spacesForProbe: spacesForProbe,
            wsRowsForProbe: wsRowsForProbe,
            cgBoundsForProbe: cgBoundsForProbe,
            commitMode: .commitSingleApp
        )

        if var pass = activePass, pass.generation == generation {
            pass.remainingLateCount = max(0, pass.remainingLateCount - 1)
            if pass.remainingLateCount == 0 {
                destroyedDuringCurrentPass.removeAll()
                activePass = nil
            } else {
                activePass = pass
            }
        }
    }

    private func handleProbeCompleted(app: AppSnapshot, result: AppResolutionResult) {
        guard isRunning else { return }
        let spacesForProbe = lastSpacesSnapshot ?? bridge.managedSpaces()
        let wsRowsForProbe = lastWSRowsByPID[app.pid] ?? []
        let cgBoundsForProbe = lastCGBoundsByWid

        _ = applyAppResult(
            result,
            app: app,
            priorRecordsOverride: nil,
            liveWindowIDs: nil,
            destroyedWindowIDs: destroyedDuringCurrentPass,
            now: CFAbsoluteTimeGetCurrent(),
            spacesForProbe: spacesForProbe,
            wsRowsForProbe: wsRowsForProbe,
            cgBoundsForProbe: cgBoundsForProbe,
            commitMode: .commitSingleApp
        )
    }

    // MARK: - Unified Per-App Result Application (Item 2b)

    /// Single unified path for applying one application's resolution or probe result to the store.
    /// Always filters against live WindowServer windows + `destroyedWindowIDs`, delegates merge
    /// decisions to pure `AppResultMerger.merge`, updates AX registry/subscriptions, and hands
    /// remaining unresolved windows to `ProbeScheduler`.
    @discardableResult
    private func applyAppResult(
        _ result: AppResolutionResult,
        app: AppSnapshot,
        priorRecordsOverride: [WindowID: WindowMetadata]?,
        liveWindowIDs: Set<CGWindowID>?,
        destroyedWindowIDs: Set<WindowID>,
        now: TimeInterval,
        spacesForProbe: ManagedSpacesSnapshot?,
        wsRowsForProbe: [WindowServerWindowRow],
        cgBoundsForProbe: [CGWindowID: WindowRect],
        commitMode: AppResultCommitMode
    ) -> AppliedAppOutcome {
        if result.apiDisabled {
            onAccessibilityDisabled?(result.pid)
        } else if !result.appUnresponsive && (!result.resolvedWindows.isEmpty || result.focusedID != nil) {
            onAccessibilityHealthy?()
        }

        // For asynchronous single-app paths (late results, probes, single-app refreshes),
        // abort immediately if the app has terminated in the meantime.
        if commitMode == .commitSingleApp {
            guard let runningApp = NSRunningApplication(processIdentifier: result.pid),
                  !runningApp.isTerminated
            else {
                return AppliedAppOutcome(windows: [], focusedID: nil, observedWSWindowIDs: [], probeWindowIDs: [])
            }
        }

        let effectiveLiveWids = liveWindowIDs ?? liveCGWindowIDs(forPID: result.pid)

        let priorRecords: [WindowID: WindowMetadata]
        if let priorRecordsOverride {
            priorRecords = priorRecordsOverride
        } else {
            var collected: [WindowID: WindowMetadata] = [:]
            for id in store.allTrackedIDs {
                if let rec = store.record(for: id), rec.pid == result.pid {
                    collected[id] = rec
                }
            }
            priorRecords = collected
        }

        // Preserve already-tracked windows that weren't part of an incremental probe pass.
        var baseResolvedWindows = result.resolvedWindows
        if result.isIncrementalProbe {
            let newlyResolvedIDs = Set(result.resolvedWindows.map(\.id))
            for (id, existing) in priorRecords
                where !result.probedWindowIDs.contains(id) && !newlyResolvedIDs.contains(id)
            {
                baseResolvedWindows.append(existing)
            }
        }

        // If this result came from a background probe step, advance ProbeCoverageTracker first so
        // any window that just finished full [0, coverageLimit) coverage immediately enters cooldown
        // before AppResultMerger computes the surviving visible set.
        if result.isIncrementalProbe,
           let outcome = result.probeOutcome,
           let nextCursor = result.probeNextCursor
        {
            let resolvedIDs = Set(result.resolvedWindows.map(\.id))
            let stillUnresolvedIDs = Set(result.unresolvedCandidates.map(\.windowID))
            _ = probeTracker.recordProbeStep(
                pid: result.pid,
                resolvedIDs: resolvedIDs,
                stillUnresolvedIDs: stillUnresolvedIDs,
                nextCursor: nextCursor,
                outcome: outcome,
                now: now
            )
        }

        let isAppExcluded: Bool = {
            guard let bundleID = app.bundleIdentifier else { return false }
            return store.filterConfig.excludedBundleIDs.contains(bundleID)
        }()

        let mergeInput = AppResultMergeInput(
            pid: result.pid,
            bundleIdentifier: app.bundleIdentifier,
            appName: app.localizedName,
            appIsHidden: app.isHidden,
            isAppExcluded: isAppExcluded,
            resolvedWindows: baseResolvedWindows,
            unresolvedCandidates: result.unresolvedCandidates,
            priorRecords: priorRecords,
            now: now
        )
        let merged = AppResultMerger.merge(mergeInput, tracker: &probeTracker)

        // Filter out any window that closed in WindowServer or emitted an AX destroy notification
        // while the async resolution / probe was in flight.
        // Live sampling on macOS 26.7.1 confirmed CGWindowListCopyWindowInfo([.optionAll]) includes
        // minimized windows on both current and other spaces, so all windows are filtered uniformly.
        let filteredWindows = merged.finalWindows.filter { meta in
            if destroyedWindowIDs.contains(meta.id) {
                return false
            }
            if let rawWid = meta.windowNumber {
                guard effectiveLiveWids.contains(CGWindowID(rawWid)) else {
                    return false
                }
            }
            return true
        }

        let liveWindowIDSet = Set(effectiveLiveWids.map { WindowID(UInt64($0)) })
        let activeProbeCandidates = merged.probeWindowIDs.filter { id in
            !destroyedWindowIDs.contains(id) && liveWindowIDSet.contains(id)
        }
        let probeableIDs: Set<WindowID>
        if isAppExcluded {
            probeableIDs = []
        } else {
            probeableIDs = probeTracker.registerPending(
                pid: result.pid,
                windowIDs: activeProbeCandidates,
                now: now
            )
        }

        // Register AX elements & per-window subscriptions for surviving resolved windows.
        let survivingIDs = Set(filteredWindows.map(\.id))
        for (wid, el) in result.resolvedElements where survivingIDs.contains(wid) {
            if let rawWid = UInt32(exactly: wid.rawValue) {
                registry.register(element: el, pid: result.pid, windowNumber: CGWindowID(rawWid))
            }
            observerManager.subscribeWindowNotifications(pid: result.pid, windowID: wid, element: el)
        }

        let liveFocusedID = result.focusedID.flatMap { survivingIDs.contains($0) ? $0 : nil }

        if commitMode == .commitSingleApp {
            for (oldID, handle) in registry.handles(forPID: result.pid) where !survivingIDs.contains(oldID) {
                observerManager.unsubscribeWindowNotifications(
                    pid: result.pid,
                    windowID: oldID,
                    element: handle.element
                )
                registry.remove(id: oldID)
            }
            store.reconcileAppWindows(
                pid: result.pid,
                windows: filteredWindows,
                focusedID: (app.isActive && !result.isIncrementalProbe) ? liveFocusedID : nil
            )
            if app.isActive && !result.isIncrementalProbe {
                snapshotLock.withLock { $0.activeFocusedWindowID = liveFocusedID }
            }
            publishSnapshot()
        }

        // Handoff unresolved windows to background ProbeScheduler (skipped for excluded apps).
        if !probeableIDs.isEmpty, let spacesForProbe {
            let candidatesByID = Dictionary(
                result.unresolvedCandidates.map { ($0.windowID, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let wsRowsByWid = Dictionary(
                wsRowsForProbe.map { ($0.windowID, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let request = ProbeScheduler.ProbeRequest(
                app: app,
                targetWindowIDs: probeableIDs,
                startCursor: probeTracker.startCursor(forPID: result.pid),
                candidatesByID: candidatesByID,
                wsRowsByWid: wsRowsByWid,
                spaces: spacesForProbe,
                cgBoundsByWid: cgBoundsForProbe,
                appUnresponsive: result.appUnresponsive
            )
            probeScheduler.schedule(request, isFollowUp: result.isIncrementalProbe)
        } else {
            probeScheduler.cancel(pid: result.pid)
        }

        return AppliedAppOutcome(
            windows: filteredWindows,
            focusedID: liveFocusedID,
            observedWSWindowIDs: result.observedWSWindowIDs,
            probeWindowIDs: probeableIDs
        )
    }

    // MARK: - Async Single-App Refresh (Item 3)

    private func refreshSingleAppAsync(_ app: AppSnapshot) {
        guard isRunning else { return }

        if bridge.isFullModeAvailable,
           let spaces = bridge.managedSpaces(),
           let wsRows = bridge.allSpaceWindowRows(spaces: spaces)
        {
            let cgBounds = captureAllCGWindowBounds()
            let pidRows = WindowResolver.filterCandidateRows(
                wsRows,
                for: app,
                cgBoundsByWid: cgBounds,
                minimumWindowSize: store.filterConfig.minimumWindowSize
            )
            let filterConfigSnapshot = store.filterConfig
            lastSpacesSnapshot = spaces
            lastWSRowsByPID[app.pid] = pidRows
            lastCGBoundsByWid = cgBounds

            let op = BlockOperation { [weak self] in
                guard let self else { return }
                let res = self.resolver.resolveFast(
                    app: app,
                    wsRows: pidRows,
                    spaces: spaces,
                    cgBoundsByWid: cgBounds,
                    filterConfig: filterConfigSnapshot
                )
                self.workQueue.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    _ = self.applyAppResult(
                        res,
                        app: app,
                        priorRecordsOverride: nil,
                        liveWindowIDs: nil,
                        destroyedWindowIDs: self.destroyedDuringCurrentPass,
                        now: CFAbsoluteTimeGetCurrent(),
                        spacesForProbe: spaces,
                        wsRowsForProbe: pidRows,
                        cgBoundsForProbe: cgBounds,
                        commitMode: .commitSingleApp
                    )
                }
            }
            resolveOperationQueue.addOperation(op)
            return
        }

        // Public-API fallback single-app refresh.
        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var usedZIndices = Set<Int>()
        var zSortable: [(WindowID, Int)] = []
        let (windows, focusedID) = resolver.enumerateWindowsFallback(
            for: app,
            spaceSnapshot: spaceSnapshot,
            usedZIndices: &usedZIndices,
            zSortable: &zSortable,
            onAPIDisabled: { [weak self] in self?.onAccessibilityDisabled?(app.pid) },
            subscribeWindow: { [weak self] pid, wid, el in
                self?.observerManager.subscribeWindowNotifications(pid: pid, windowID: wid, element: el)
            }
        )
        if !windows.isEmpty || focusedID != nil {
            onAccessibilityHealthy?()
        }
        store.reconcileAppWindows(pid: app.pid, windows: windows, focusedID: app.isActive ? focusedID : nil)
        if app.isActive {
            snapshotLock.withLock { $0.activeFocusedWindowID = focusedID }
        }
        publishSnapshot()
    }

    // MARK: - Public-API Fallback Reconciliation

    private func performPublicFallbackReconcile(apps: [AppSnapshot], isInitialSeed: Bool) {
        activePass?.timeoutItem?.cancel()
        activePass = nil
        destroyedDuringCurrentPass.removeAll()
        fullModePassGeneration &+= 1
        let startFocusVersion = snapshotLock.withLock { $0.focusVersion }

        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var usedZIndices = Set<Int>()
        var allMetadata: [WindowMetadata] = []
        var zSortable: [(WindowID, Int)] = []
        var activeFocusedID: WindowID?

        for app in apps {
            observerManager.attachObserverIfNeeded(pid: app.pid)
            let (windows, focusedID) = resolver.enumerateWindowsFallback(
                for: app,
                spaceSnapshot: spaceSnapshot,
                usedZIndices: &usedZIndices,
                zSortable: &zSortable,
                onAPIDisabled: { [weak self] in self?.onAccessibilityDisabled?(app.pid) },
                subscribeWindow: { [weak self] pid, wid, el in
                    self?.observerManager.subscribeWindowNotifications(pid: pid, windowID: wid, element: el)
                }
            )
            if !windows.isEmpty || focusedID != nil {
                onAccessibilityHealthy?()
            }
            allMetadata.append(contentsOf: windows)
            if app.isActive, let focusedID {
                activeFocusedID = focusedID
            }
        }

        let focusUnchanged = snapshotLock.withLock { $0.focusVersion == startFocusVersion }
        let appliedFocusedID = focusUnchanged ? activeFocusedID : nil
        let zOrderedIDs = zSortable.sorted { $0.1 < $1.1 }.map(\.0)
        if isInitialSeed {
            store.seedInitialWindows(allMetadata, zOrderedIDs: zOrderedIDs)
            if let appliedFocusedID {
                store.promoteToFront(appliedFocusedID, isOwnerAppActive: true)
            }
        } else {
            store.reconcileAllWindows(allMetadata, zOrderedIDs: zOrderedIDs, focusedID: appliedFocusedID)
        }

        if focusUnchanged {
            let resolvedFocusedID = activeFocusedID
            snapshotLock.withLock { state in
                if state.focusVersion == startFocusVersion {
                    state.activeFocusedWindowID = resolvedFocusedID
                }
            }
        }
        publishSnapshot()
    }

    // MARK: - App Lifecycle Handlers

    private func handleApplicationLaunched(_ app: AppSnapshot) {
        upsertRunningRegularApp(app, activatedAt: app.isActive ? CFAbsoluteTimeGetCurrent() : nil)
        observerManager.attachObserverIfNeeded(pid: app.pid)
        publishSnapshot()
        refreshSingleAppAsync(app)

        workQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isRunning else { return }
            self.observerManager.attachObserverIfNeeded(pid: app.pid)
            self.refreshSingleAppAsync(app)
        }
    }

    private func handleApplicationTerminated(pid: pid_t) {
        probeScheduler.cancel(pid: pid)
        observerManager.removeAppObserver(pid: pid)
        lastWSRowsByPID.removeValue(forKey: pid)
        runningRegularAppsByPID.removeValue(forKey: pid)
        lastActivatedAtByPID.removeValue(forKey: pid)

        let removedIDs = Set(registry.handles(forPID: pid).keys).union(
            store.allTrackedIDs.filter { store.record(for: $0)?.pid == pid }
        )
        probeTracker.removeApp(pid: pid, windowIDs: removedIDs)
        destroyedDuringCurrentPass.formUnion(removedIDs)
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
        upsertRunningRegularApp(app, activatedAt: CFAbsoluteTimeGetCurrent())
        observerManager.attachObserverIfNeeded(pid: app.pid)

        let appElement = AXUIElementCreateApplication(app.pid)
        AXUtilities.setTimeout(appElement)

        let (focusErr, focusedElement) = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute)
        if focusErr == .apiDisabled {
            onAccessibilityDisabled?(app.pid)
            return
        }

        let targetWindow: AXUIElement?
        if let focusedElement {
            onAccessibilityHealthy?()
            targetWindow = focusedElement
        } else {
            let (mainErr, mainElement) = AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute)
            if mainErr == .apiDisabled {
                onAccessibilityDisabled?(app.pid)
                return
            }
            if mainElement != nil {
                onAccessibilityHealthy?()
            }
            targetWindow = mainElement
        }

        if let targetWindow,
           let metadata = resolver.buildSingleWindowMetadata(
               for: targetWindow,
               app: app,
               minimumWindowSize: store.filterConfig.minimumWindowSize
           )
        {
            probeTracker.markResolved(metadata.id)
            observerManager.subscribeWindowNotifications(pid: app.pid, windowID: metadata.id, element: targetWindow)
            store.upsert(metadata, promoteToFront: true)
            let isIncluded = WindowFilter.shouldInclude(metadata, config: store.filterConfig)
            snapshotLock.withLock { state in
                state.activeFocusedWindowID = isIncluded ? metadata.id : nil
                state.focusVersion &+= 1
            }
            publishSnapshot()
            return
        }

        // Activated app has no standard focused window (e.g. Finder desktop wallpaper or windowless app).
        snapshotLock.withLock { state in
            state.activeFocusedWindowID = nil
            state.focusVersion &+= 1
        }
        publishSnapshot()
        refreshSingleAppAsync(app)
    }

    // MARK: - AX Notification Handling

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
                destroyedDuringCurrentPass.insert(existingID)
                observerManager.unsubscribeWindowNotifications(pid: pid, windowID: existingID, element: element)
                store.removeWindow(existingID)
                registry.remove(id: existingID)
                snapshotLock.withLock { state in
                    if state.activeFocusedWindowID == existingID {
                        state.activeFocusedWindowID = nil
                        state.focusVersion &+= 1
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
                        state.focusVersion &+= 1
                    }
                }
                publishSnapshot()
            } else if let app = currentAppSnapshot(forPID: pid) {
                refreshSingleAppAsync(app)
            }

        case kAXWindowDeminiaturizedNotification:
            if let existingID = resolveWindowID(for: element, pid: pid) {
                store.updateMinimized(id: existingID, isMinimized: false)
                if let wid = store.record(for: existingID)?.windowNumber,
                   let spaces = bridge.managedSpaces(),
                   let sids = bridge.spaces(for: CGWindowID(wid))
                {
                    store.updateSpaceLocation(
                        id: existingID,
                        spaceLocation: WindowResolver.mapSpaceClassification(spaces.classify(spaceIDs: sids))
                    )
                }
                if let app = currentAppSnapshot(forPID: pid), app.isActive {
                    store.promoteToFront(existingID, isOwnerAppActive: true)
                    snapshotLock.withLock { state in
                        state.activeFocusedWindowID = existingID
                        state.focusVersion &+= 1
                    }
                }
                publishSnapshot()
            } else if let app = currentAppSnapshot(forPID: pid) {
                refreshSingleAppAsync(app)
            }

        case kAXWindowCreatedNotification:
            guard let app = currentAppSnapshot(forPID: pid) else { return }
            if let metadata = resolver.buildSingleWindowMetadata(
                for: element,
                app: app,
                minimumWindowSize: store.filterConfig.minimumWindowSize
            ) {
                destroyedDuringCurrentPass.remove(metadata.id)
                probeTracker.markResolved(metadata.id)
                observerManager.subscribeWindowNotifications(pid: pid, windowID: metadata.id, element: element)
                store.upsert(metadata, promoteToFront: app.isActive)
                if app.isActive && WindowFilter.shouldInclude(metadata, config: store.filterConfig) {
                    snapshotLock.withLock { state in
                        state.activeFocusedWindowID = metadata.id
                        state.focusVersion &+= 1
                    }
                }
                publishSnapshot()
            }

        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXApplicationActivatedNotification:
            guard let app = currentAppSnapshot(forPID: pid) else { return }
            // ONLY promote focus changes when the owning app is genuinely active.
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
                snapshotLock.withLock { state in
                    state.activeFocusedWindowID = nil
                    state.focusVersion &+= 1
                }
                // Apps like WeChat order out their last window on close without firing
                // kAXUIElementDestroyedNotification; refresh immediately so the windowless app entry appears.
                let hasTrackedWindows = store.allTrackedIDs.contains { store.record(for: $0)?.pid == pid }
                if hasTrackedWindows {
                    refreshSingleAppAsync(app)
                }
                return
            }

            let previousFocusedID = snapshotLock.withLock { $0.activeFocusedWindowID }

            if let existingID = resolveWindowID(for: windowElement, pid: pid),
               let existingRecord = store.record(for: existingID)
            {
                if let previousFocusedID, previousFocusedID != existingID {
                    pruneIfOrderedOut(windowID: previousFocusedID, expectedPID: pid, appIsHidden: app.isHidden)
                }
                observerManager.subscribeWindowNotifications(pid: pid, windowID: existingID, element: windowElement)
                if !existingRecord.isMinimized {
                    store.promoteToFront(existingID, isOwnerAppActive: true)
                    let included = WindowFilter.shouldInclude(existingRecord, config: store.filterConfig)
                    snapshotLock.withLock { state in
                        state.activeFocusedWindowID = included ? existingID : nil
                        state.focusVersion &+= 1
                    }
                    publishSnapshot()
                }
            } else if let metadata = resolver.buildSingleWindowMetadata(
                for: windowElement,
                app: app,
                minimumWindowSize: store.filterConfig.minimumWindowSize
            ) {
                if let previousFocusedID, previousFocusedID != metadata.id {
                    pruneIfOrderedOut(windowID: previousFocusedID, expectedPID: pid, appIsHidden: app.isHidden)
                }
                destroyedDuringCurrentPass.remove(metadata.id)
                probeTracker.markResolved(metadata.id)
                observerManager.subscribeWindowNotifications(pid: pid, windowID: metadata.id, element: windowElement)
                store.upsert(metadata, promoteToFront: !metadata.isMinimized)
                let included = WindowFilter.shouldInclude(metadata, config: store.filterConfig)
                snapshotLock.withLock { state in
                    state.activeFocusedWindowID = included ? metadata.id : nil
                    state.focusVersion &+= 1
                }
                publishSnapshot()
            }

        default:
            break
        }
    }

    // MARK: - Helpers

    /// Removes a previously focused window immediately if its app ordered it out on close
    /// without emitting `kAXUIElementDestroyedNotification` (e.g. closing WeChat's main window
    /// while mini-program windows of the same PID remain open and take focus).
    private func pruneIfOrderedOut(windowID: WindowID, expectedPID: pid_t, appIsHidden: Bool) {
        guard bridge.isFullModeAvailable,
              let record = store.record(for: windowID),
              record.pid == expectedPID,
              let rawWid = record.windowNumber
        else { return }

        if let row = bridge.windowRow(for: CGWindowID(rawWid)) {
            let isStillLive = row.isOrderedIn || row.isMinimizedTag || row.isHiddenAppTag || appIsHidden
            guard !isStillLive else { return }
        }

        destroyedDuringCurrentPass.insert(windowID)
        if let handle = registry.element(for: windowID) {
            observerManager.unsubscribeWindowNotifications(
                pid: handle.pid,
                windowID: windowID,
                element: handle.element
            )
        }
        registry.remove(id: windowID)
        store.removeWindow(windowID)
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

    private func syncRunningRegularApps(_ apps: [AppSnapshot]) {
        let now = CFAbsoluteTimeGetCurrent()
        var livePIDs = Set<pid_t>()
        livePIDs.reserveCapacity(apps.count)
        var nextMap: [pid_t: RunningRegularApp] = [:]
        nextMap.reserveCapacity(apps.count)

        for app in apps where app.pid != selfPID {
            livePIDs.insert(app.pid)
            if app.isActive && lastActivatedAtByPID[app.pid] == nil {
                lastActivatedAtByPID[app.pid] = now
            }
            nextMap[app.pid] = RunningRegularApp(
                pid: app.pid,
                bundleIdentifier: app.bundleIdentifier,
                appName: app.localizedName,
                isHidden: app.isHidden,
                lastActivatedAt: lastActivatedAtByPID[app.pid]
            )
        }

        runningRegularAppsByPID = nextMap
        lastActivatedAtByPID = lastActivatedAtByPID.filter { livePIDs.contains($0.key) }
    }

    private func upsertRunningRegularApp(_ app: AppSnapshot, activatedAt: TimeInterval? = nil) {
        guard app.pid != selfPID else { return }
        if let activatedAt {
            lastActivatedAtByPID[app.pid] = activatedAt
        }
        runningRegularAppsByPID[app.pid] = RunningRegularApp(
            pid: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            appName: app.localizedName,
            isHidden: app.isHidden,
            lastActivatedAt: lastActivatedAtByPID[app.pid]
        )
    }

    private func publishSnapshot() {
        let windows = store.orderedWindows()
        let appEntries = WindowlessAppResolver.appEntries(
            runningRegularApps: Array(runningRegularAppsByPID.values),
            listedWindows: windows,
            config: store.filterConfig
        )
        let ordered = windows + appEntries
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
