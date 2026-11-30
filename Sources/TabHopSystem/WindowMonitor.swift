import AppKit
import ApplicationServices
import Foundation
import os
import TabHopCore

fileprivate final class AXObserverContext {
    let pid: pid_t
    weak var monitor: WindowMonitor?

    init(pid: pid_t, monitor: WindowMonitor) {
        self.pid = pid
        self.monitor = monitor
    }
}

public final class WindowMonitor: @unchecked Sendable {
    private struct AppObserverEntry {
        let observer: AXObserver
        let context: AXObserverContext
    }

    private struct SnapshotState: @unchecked Sendable {
        var items: [WindowItem] = []
        var iconsByPID: [pid_t: NSImage] = [:]
    }

    public let registry = AXElementRegistry()

    private let workQueue = DispatchQueue(label: "com.tabhop.window-monitor.work", qos: .userInitiated)
    private let observerThread = AXObserverRunLoopThread()
    private let snapshotLock = OSAllocatedUnfairLock(initialState: SnapshotState())

    private var store: WindowListStore
    private var appObservers: [pid_t: AppObserverEntry] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isRunning = false
    private var spaceChangeDebounceItem: DispatchWorkItem?
    private let selfPID: pid_t = ProcessInfo.processInfo.processIdentifier

    public var onWindowsChanged: (@Sendable ([WindowItem]) -> Void)?
    public var onAccessibilityDisabled: (@Sendable () -> Void)?

    public init(filterConfig: WindowFilterConfig = WindowFilterConfig()) {
        var config = filterConfig
        config.selfPID = ProcessInfo.processInfo.processIdentifier
        self.store = WindowListStore(filterConfig: config)
    }

    deinit {
        stop()
    }

    // MARK: - Public API (Main Thread Safe, O(1))

    public func currentWindows() -> [WindowItem] {
        snapshotLock.withLock { $0.items }
    }

    public func icon(forPID pid: pid_t) -> NSImage? {
        snapshotLock.withLock { $0.iconsByPID[pid] }
    }

    public func updateFilterConfig(_ config: WindowFilterConfig) {
        var updated = config
        updated.selfPID = selfPID
        let finalConfig = updated
        workQueue.async { [weak self] in
            guard let self else { return }
            self.store.filterConfig = finalConfig
            self.publishSnapshot()
        }
    }

    public func optimisticallyPromoteToFront(_ id: WindowID) {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.store.updateMinimized(id: id, isMinimized: false)
            self.store.promoteToFront(id)
            self.publishSnapshot()
        }
    }

    @MainActor
    public func start() {
        guard !isRunning else { return }
        isRunning = true

        AXUtilities.setSystemWideTimeout(seconds: AXUtilities.defaultTimeout)
        observerThread.start()
        subscribeWorkspaceNotifications()

        let appsSnapshot = captureRunningRegularApps()
        workQueue.async { [weak self] in
            self?.performInitialScan(apps: appsSnapshot)
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false

        let observersToRemove = workspaceObservers
        workspaceObservers.removeAll()
        if !observersToRemove.isEmpty {
            let center = NSWorkspace.shared.notificationCenter
            for token in observersToRemove {
                center.removeObserver(token)
            }
        }

        workQueue.sync {
            spaceChangeDebounceItem?.cancel()
            spaceChangeDebounceItem = nil
            removeAllAppObservers()
            registry.removeAll()
            store = WindowListStore(filterConfig: store.filterConfig)
        }

        observerThread.stop()
        snapshotLock.withLock { state in
            state.items = []
            state.iconsByPID.removeAll()
        }
    }

    // MARK: - Workspace Notifications

    private struct AppSnapshot: Sendable {
        let pid: pid_t
        let bundleIdentifier: String?
        let localizedName: String
        let isHidden: Bool
        let isActive: Bool
    }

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
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular,
                  app.processIdentifier != self.selfPID
            else { return }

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
                self.refreshSingleApp(snapshot, spaceSnapshot: CGWindowSpaceSnapshot.capture())
                self.publishSnapshot()
            }
        }

        let spaceToken = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let apps = MainActor.assumeIsolated {
                self.captureRunningRegularApps()
            }
            self.workQueue.async { [weak self] in
                self?.handleActiveSpaceChanged(apps: apps)
            }
            // Follow-up pass after Space switch animation settles.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, self.isRunning else { return }
                let settledApps = MainActor.assumeIsolated {
                    self.captureRunningRegularApps()
                }
                self.workQueue.async { [weak self] in
                    self?.handleActiveSpaceChanged(apps: settledApps)
                }
            }
        }

        workspaceObservers = [activateToken, launchToken, terminateToken, hideToken, unhideToken, spaceToken]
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

    // MARK: - Scanning & Reconciliation (workQueue)

    private func performInitialScan(apps: [AppSnapshot]) {
        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var usedZIndices = Set<Int>()
        var allMetadata: [WindowMetadata] = []
        var zSortable: [(WindowID, Int)] = []
        var activeFocusedID: WindowID?

        for app in apps {
            attachObserverIfNeeded(pid: app.pid)
            let (windows, focusedID) = enumerateWindows(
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
        store.seedInitialWindows(allMetadata, zOrderedIDs: zOrderedIDs)
        if let activeFocusedID {
            store.promoteToFront(activeFocusedID)
        }
        publishSnapshot()
    }

    private func handleActiveSpaceChanged(apps: [AppSnapshot]) {
        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var usedZIndices = Set<Int>()
        var allMetadata: [WindowMetadata] = []
        var zSortable: [(WindowID, Int)] = []
        var activeFocusedID: WindowID?

        for app in apps {
            attachObserverIfNeeded(pid: app.pid)
            let (windows, focusedID) = enumerateWindows(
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
        store.reconcileAllWindows(allMetadata, zOrderedIDs: zOrderedIDs, focusedID: activeFocusedID)
        publishSnapshot()
    }

    private func handleApplicationLaunched(_ app: AppSnapshot) {
        attachObserverIfNeeded(pid: app.pid)
        refreshSingleApp(app, spaceSnapshot: CGWindowSpaceSnapshot.capture())
        publishSnapshot()

        // Newly launched apps often create their first window shortly after launch notification.
        workQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isRunning else { return }
            self.attachObserverIfNeeded(pid: app.pid)
            self.refreshSingleApp(app, spaceSnapshot: CGWindowSpaceSnapshot.capture())
            self.publishSnapshot()
        }
    }

    private func handleApplicationTerminated(pid: pid_t) {
        removeAppObserver(pid: pid)
        registry.removeAll(forPID: pid)
        store.removeAllWindows(forPID: pid)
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

        if let targetWindow {
            let spaceSnapshot = CGWindowSpaceSnapshot.capture()
            var used = Set<Int>()
            var zSortable: [(WindowID, Int)] = []
            if let metadata = buildMetadata(
                for: targetWindow,
                app: app,
                spaceSnapshot: spaceSnapshot,
                usedZIndices: &used,
                zSortable: &zSortable
            ) {
                store.upsert(metadata, promoteToFront: true)
                publishSnapshot()
                return
            }
        }

        // Fallback: refresh this app's windows if focused window wasn't directly readable.
        refreshSingleApp(app, spaceSnapshot: CGWindowSpaceSnapshot.capture())
        publishSnapshot()
    }

    private func refreshSingleApp(_ app: AppSnapshot, spaceSnapshot: CGWindowSpaceSnapshot) {
        var usedZIndices = Set<Int>()
        var zSortable: [(WindowID, Int)] = []
        let (windows, focusedID) = enumerateWindows(
            for: app,
            spaceSnapshot: spaceSnapshot,
            usedZIndices: &usedZIndices,
            zSortable: &zSortable
        )
        store.reconcileAppWindows(pid: app.pid, windows: windows, focusedID: app.isActive ? focusedID : nil)
    }

    private func enumerateWindows(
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
        guard err == .success else {
            return ([], nil)
        }

        var focusedElement: AXUIElement?
        if app.isActive {
            let (_, focused) = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute)
            focusedElement = focused ?? AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute).1
        }

        var results: [WindowMetadata] = []
        results.reserveCapacity(axWindows.count)
        var focusedID: WindowID?

        for windowElement in axWindows {
            if let metadata = buildMetadata(
                for: windowElement,
                app: app,
                spaceSnapshot: spaceSnapshot,
                usedZIndices: &usedZIndices,
                zSortable: &zSortable
            ) {
                results.append(metadata)
                if let focusedElement, CFEqual(windowElement, focusedElement) {
                    focusedID = metadata.id
                }
            }
        }

        return (results, focusedID)
    }

    private func buildMetadata(
        for windowElement: AXUIElement,
        app: AppSnapshot,
        spaceSnapshot: CGWindowSpaceSnapshot,
        usedZIndices: inout Set<Int>,
        zSortable: inout [(WindowID, Int)]
    ) -> WindowMetadata? {
        AXUtilities.setTimeout(windowElement)

        let role = AXUtilities.copyString(windowElement, attribute: kAXRoleAttribute)
        guard role == kAXWindowRole else {
            return nil
        }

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
            // If CGWindowList shows no matching on-screen window for this frame, it's on another Space
            // or not currently on-screen.
            isOnCurrentSpace = false
        }

        return WindowMetadata(
            id: id,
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
            isAppHidden: app.isHidden
        )
    }

    // MARK: - Per-App AXObserver Management

    private static let observedNotifications: [String] = [
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXTitleChangedNotification,
        kAXApplicationActivatedNotification,
    ]

    private func attachObserverIfNeeded(pid: pid_t) {
        guard appObservers[pid] == nil else { return }

        var observerRef: AXObserver?
        let createErr = AXObserverCreate(pid, axObserverCallback, &observerRef)
        if createErr == .apiDisabled {
            onAccessibilityDisabled?()
            return
        }
        guard createErr == .success, let observer = observerRef else { return }

        let context = AXObserverContext(pid: pid, monitor: self)
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        let appElement = AXUIElementCreateApplication(pid)
        AXUtilities.setTimeout(appElement)

        for notification in Self.observedNotifications {
            _ = AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
        }

        appObservers[pid] = AppObserverEntry(observer: observer, context: context)
        let source = AXObserverGetRunLoopSource(observer)
        nonisolated(unsafe) let unsafeSource = source
        observerThread.perform {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), unsafeSource, .defaultMode)
        }
    }

    private func removeAppObserver(pid: pid_t) {
        guard let entry = appObservers.removeValue(forKey: pid) else { return }
        let source = AXObserverGetRunLoopSource(entry.observer)
        nonisolated(unsafe) let unsafeSource = source
        // Wait synchronously for source removal on the RunLoop thread before releasing entry.context.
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

    fileprivate func enqueueAXEvent(pid: pid_t, element: AXUIElement, notification: String) {
        nonisolated(unsafe) let unsafeElement = element
        workQueue.async { [weak self] in
            self?.handleAXEvent(pid: pid, element: unsafeElement, notification: notification)
        }
    }

    private func handleAXEvent(pid: pid_t, element: AXUIElement, notification: String) {
        guard isRunning else { return }

        switch notification {
        case kAXUIElementDestroyedNotification:
            if let existingID = registry.existingID(for: element, pid: pid) {
                store.removeWindow(existingID)
                registry.remove(id: existingID)
                publishSnapshot()
            }

        case kAXTitleChangedNotification:
            if let existingID = registry.existingID(for: element, pid: pid) {
                AXUtilities.setTimeout(element)
                if let newTitle = AXUtilities.copyString(element, attribute: kAXTitleAttribute) {
                    store.updateTitle(id: existingID, title: newTitle)
                    publishSnapshot()
                }
            }

        case kAXWindowMiniaturizedNotification:
            if let existingID = registry.existingID(for: element, pid: pid) {
                store.updateMinimized(id: existingID, isMinimized: true)
                publishSnapshot()
            } else if let app = currentAppSnapshot(forPID: pid) {
                refreshSingleApp(app, spaceSnapshot: CGWindowSpaceSnapshot.capture())
                publishSnapshot()
            }

        case kAXWindowDeminiaturizedNotification:
            if let existingID = registry.existingID(for: element, pid: pid) {
                AXUtilities.setTimeout(element)
                let origin = AXUtilities.copyCGPoint(element, attribute: kAXPositionAttribute) ?? .zero
                let size = AXUtilities.copyCGSize(element, attribute: kAXSizeAttribute) ?? .zero
                let frame = WindowRect(
                    x: Double(origin.x),
                    y: Double(origin.y),
                    width: Double(size.width),
                    height: Double(size.height)
                )
                store.updateMinimized(id: existingID, isMinimized: false)
                store.updateFrameAndSpace(id: existingID, frame: frame, isOnCurrentSpace: true)
                if let app = currentAppSnapshot(forPID: pid), app.isActive {
                    store.promoteToFront(existingID)
                }
                publishSnapshot()
            } else if let app = currentAppSnapshot(forPID: pid) {
                refreshSingleApp(app, spaceSnapshot: CGWindowSpaceSnapshot.capture())
                publishSnapshot()
            }

        case kAXWindowCreatedNotification:
            guard let app = currentAppSnapshot(forPID: pid) else { return }
            let spaceSnapshot = CGWindowSpaceSnapshot.capture()
            var used = Set<Int>()
            var zSortable: [(WindowID, Int)] = []
            if let metadata = buildMetadata(
                for: element,
                app: app,
                spaceSnapshot: spaceSnapshot,
                usedZIndices: &used,
                zSortable: &zSortable
            ) {
                store.upsert(metadata, promoteToFront: app.isActive)
                publishSnapshot()
            }

        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXApplicationActivatedNotification:
            guard let app = currentAppSnapshot(forPID: pid) else { return }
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

            guard let windowElement else { return }
            let promote = app.isActive || notification == kAXFocusedWindowChangedNotification
            if let existingID = registry.existingID(for: windowElement, pid: pid),
               let existingRecord = store.record(for: existingID)
            {
                if promote && !existingRecord.isMinimized {
                    store.promoteToFront(existingID)
                    publishSnapshot()
                }
            } else {
                let spaceSnapshot = CGWindowSpaceSnapshot.capture()
                var used = Set<Int>()
                var zSortable: [(WindowID, Int)] = []
                if let metadata = buildMetadata(
                    for: windowElement,
                    app: app,
                    spaceSnapshot: spaceSnapshot,
                    usedZIndices: &used,
                    zSortable: &zSortable
                ) {
                    store.upsert(metadata, promoteToFront: promote && !metadata.isMinimized)
                    publishSnapshot()
                }
            }

        default:
            break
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
