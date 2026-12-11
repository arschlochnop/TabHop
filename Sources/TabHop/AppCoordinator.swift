import AppKit
import MacAppShell
import MacAppShellCore
import TabHopCore
import TabHopSystem

@MainActor
final class AppCoordinator {
    private static let quickTapDelay: TimeInterval = 0.15

    private let singleInstanceGuard: SingleInstanceGuard
    private let preferencesStore = PreferencesStore()
    private let launchAtLoginController = LaunchAtLoginController()
    private let updater = GitHubUpdateChecker(metadata: AppShellConfig.metadata)
    private let permissionMonitor = AccessibilityPermissionMonitor()
    private let windowMonitor = WindowMonitor()
    private lazy var windowActivator = WindowActivator(registry: windowMonitor.registry, bridge: windowMonitor.bridge)
    private let hotkeyController = HotkeyController()
    private let statusBarController = StatusBarController()
    private let onboardingController = OnboardingWindowController()

    private lazy var aboutController = AboutWindowController(
        metadata: AppShellConfig.metadata,
        extraDiagnostics: { [weak self] in
            self?.collectExtraDiagnostics() ?? []
        },
        onCheckForUpdates: { [weak self] in
            self?.checkForUpdates(userInitiated: true, presentAlert: true)
        }
    )

    private lazy var settingsController = SettingsWindowController(
        launchAtLoginController: launchAtLoginController,
        updater: updater,
        backupConfiguration: ConfigBackupConfiguration(
            appName: AppShellConfig.metadata.appName,
            dataDirectory: preferencesStore.dataDirectoryURL,
            fileNames: [PreferencesStore.fileName]
        ),
        extraDiagnostics: { [weak self] in
            self?.collectExtraDiagnostics() ?? []
        },
        onCheckForUpdates: { [weak self] in
            self?.checkForUpdates(userInitiated: true, presentAlert: true)
        },
        onDidImportBackup: { [weak self] _ in
            self?.reloadPreferencesFromStore()
        }
    )

    private lazy var switcherPanel = SwitcherPanelController { [weak self] pid in
        self?.windowMonitor.icon(forPID: pid)
    }

    private var preferences: AppPreferences = AppPreferences()
    private var session = SwitcherSession()
    private var recentlyDismissedIDs = Set<WindowID>()
    private var quickTapWorkItem: DispatchWorkItem?
    private var activeAppObserver: NSObjectProtocol?
    private var isHotkeySuspended = false

    init(singleInstanceGuard: SingleInstanceGuard) {
        self.singleInstanceGuard = singleInstanceGuard
    }

    func start() {
        preferences = preferencesStore.load()
        preferences.launchAtLogin = launchAtLoginController.isEnabled
        applyFilterPreferences()
        switcherPanel.updateAppLabels(preferences.appLabels)
        statusBarController.updateShortcutDisplay(ShortcutFormatter.displayString(for: preferences.shortcut))

        wireCallbacks()

        // Critical: release single-instance observer right before updater terminates to self-replace,
        // so the newly launched updated instance is never blocked as a duplicate.
        updater.onBeforeTerminate = { [weak self] in
            self?.singleInstanceGuard.stopObserving()
        }
        updater.startScheduledChecks()

        let trusted = permissionMonitor.refreshNow()
        statusBarController.updatePermissionState(
            isTrusted: trusted,
            isSuspectedStale: permissionMonitor.isSuspectedStaleSignature
        )
        statusBarController.updateFullModeAvailability(isAvailable: windowMonitor.isFullModeAvailable)
        settingsController.viewModel.isFullModeAvailable = windowMonitor.isFullModeAvailable

        if trusted {
            activateMonitoringAndHotkeys()
        } else if !LaunchAtLoginController.isLaunchedAsLoginItem() {
            // Never pop up windows when launched automatically at login.
            showOnboarding()
        }

        // Event-driven permission check on app switches (zero idle polling).
        activeAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.permissionMonitor.refreshNow()
            }
        }
    }

    func stop() {
        cancelQuickTapTimer()
        updater.stopScheduledChecks()
        singleInstanceGuard.stopObserving()
        if let activeAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activeAppObserver)
            self.activeAppObserver = nil
        }
        hotkeyController.unregisterAll()
        windowMonitor.stop()
        switcherPanel.hide()
    }

    func handleAppReopen() {
        if permissionMonitor.refreshNow() {
            openSettingsWindow()
        } else {
            showOnboarding()
        }
    }

    func openSettingsWindow() {
        launchAtLoginController.refresh()
        settingsController.show(preferences: currentPreferences())
    }

    func showAboutWindow() {
        aboutController.showWindow()
    }

    func checkForUpdates(userInitiated: Bool, presentAlert: Bool) {
        Task {
            await updater.check(userInitiated: userInitiated, presentAlert: presentAlert)
        }
    }

    func reportIssue() {
        DiagnosticsReporter.openGitHubIssue(
            metadata: AppShellConfig.metadata,
            extraFields: collectExtraDiagnostics()
        )
    }

    // MARK: - Preferences API (used by Settings UI & Backup Import)

    func currentPreferences() -> AppPreferences {
        var copy = preferences
        copy.launchAtLogin = launchAtLoginController.isEnabled
        return copy
    }

    /// Hot-reloads preferences from disk immediately after a ConfigBackupPanel import
    /// without requiring an app restart.
    func reloadPreferencesFromStore() {
        let loaded = preferencesStore.load()
        let previousShortcut = preferences.shortcut
        preferences = loaded
        preferences.launchAtLogin = launchAtLoginController.isEnabled

        applyFilterPreferences()
        switcherPanel.updateAppLabels(preferences.appLabels)

        if permissionMonitor.isTrusted && !isHotkeySuspended {
            if !hotkeyController.register(shortcut: preferences.shortcut) {
                preferences.shortcut = previousShortcut
                _ = hotkeyController.register(shortcut: previousShortcut)
                preferencesStore.save(preferences)
            }
        }

        statusBarController.updateShortcutDisplay(ShortcutFormatter.displayString(for: preferences.shortcut))
        settingsController.viewModel.load(from: currentPreferences())
    }

    @discardableResult
    func updateShortcut(_ shortcut: ShortcutSpec) -> Bool {
        guard shortcut.isValidForSwitcher else { return false }
        let previous = preferences.shortcut
        if permissionMonitor.isTrusted && !isHotkeySuspended {
            guard hotkeyController.register(shortcut: shortcut) else {
                _ = hotkeyController.register(shortcut: previous)
                return false
            }
        }
        preferences.shortcut = shortcut
        preferencesStore.save(preferences)
        statusBarController.updateShortcutDisplay(ShortcutFormatter.displayString(for: shortcut))
        return true
    }

    func setHotkeysSuspended(_ suspended: Bool) {
        isHotkeySuspended = suspended
        if suspended {
            cancelActiveSession()
            hotkeyController.unregisterAll()
        } else if permissionMonitor.isTrusted {
            _ = hotkeyController.register(shortcut: preferences.shortcut)
        }
    }

    func setIncludeMinimized(_ include: Bool) {
        preferences.includeMinimized = include
        preferencesStore.save(preferences)
        applyFilterPreferences()
    }

    func setIncludeWindowlessApps(_ include: Bool) {
        preferences.includeWindowlessApps = include
        preferencesStore.save(preferences)
        applyFilterPreferences()
    }

    func setExcludedBundleIDs(_ bundleIDs: [String]) {
        preferences.excludedBundleIDs = bundleIDs
        preferencesStore.save(preferences)
        applyFilterPreferences()
    }

    func setAppLabels(_ labels: [String: AppCustomLabel]) {
        let sanitized = AppLabelResolver.sanitized(labels)
        preferences.appLabels = sanitized
        preferencesStore.save(preferences)
        switcherPanel.updateAppLabels(sanitized)
    }

    // MARK: - Diagnostics

    func collectExtraDiagnostics() -> [DiagnosticsField] {
        let permissionText: String
        if permissionMonitor.isTrusted {
            permissionText = "已授权"
        } else if permissionMonitor.isSuspectedStaleSignature {
            permissionText = "疑似签名失效（需在系统设置中删后重加）"
        } else {
            permissionText = "未授权"
        }

        let fullModeText = windowMonitor.isFullModeAvailable ? "可用" : "已降级为公开模式"

        let launchAtLoginText: String
        switch launchAtLoginController.state {
        case .enabled:
            launchAtLoginText = "已启用"
        case .requiresApproval:
            launchAtLoginText = "待系统设置批准"
        case .disabled:
            launchAtLoginText = "未启用"
        case .unavailable:
            launchAtLoginText = "不可用（非 .app 运行）"
        }

        let items = windowMonitor.currentWindows()
        let appEntriesCount = items.filter(\.isAppEntry).count
        let windowEntriesCount = items.count - appEntriesCount

        let hotkeyEngine = hotkeyController.isUsingEventTap ? "CGEventTap" : "Carbon"

        return [
            DiagnosticsField(label: "辅助功能权限", value: permissionText),
            DiagnosticsField(label: "完整模式", value: fullModeText),
            DiagnosticsField(
                label: "切换快捷键",
                value: "\(ShortcutFormatter.displayString(for: preferences.shortcut)) (\(hotkeyEngine))"
            ),
            DiagnosticsField(label: "开机自启", value: launchAtLoginText),
            DiagnosticsField(
                label: "显示选项",
                value: "最小化=\(preferences.includeMinimized ? "开" : "关"), 无窗口应用=\(preferences.includeWindowlessApps ? "开" : "关"), 排除应用数=\(preferences.excludedBundleIDs.count), 自定义标记数=\(preferences.appLabels.count)"
            ),
            DiagnosticsField(
                label: "当前追踪条目",
                value: "\(items.count)（窗口 \(windowEntriesCount) / 应用 \(appEntriesCount)）"
            ),
        ]
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        permissionMonitor.onStatusChanged = { [weak self] trusted in
            self?.handlePermissionChanged(isTrusted: trusted)
        }

        windowMonitor.onWindowsChanged = { [weak self] items in
            Task { @MainActor [weak self] in
                self?.handleWindowsUpdated(items)
            }
        }

        windowMonitor.onAccessibilityDisabled = { [weak self] pid in
            self?.permissionMonitor.reportAPIDisabled(pid: pid)
        }

        windowMonitor.onAccessibilityHealthy = { [weak self] in
            self?.permissionMonitor.reportHealthyAXCall()
        }

        windowMonitor.onFullModeAvailabilityChanged = { [weak self] isAvailable in
            Task { @MainActor [weak self] in
                self?.statusBarController.updateFullModeAvailability(isAvailable: isAvailable)
                self?.settingsController.viewModel.isFullModeAvailable = isAvailable
            }
        }

        hotkeyController.onAction = { [weak self] action in
            self?.handleHotkeyAction(action)
        }

        hotkeyController.onModifiersReleased = { [weak self] in
            self?.handleModifiersReleased()
        }

        statusBarController.onMenuWillOpen = { [weak self] in
            self?.permissionMonitor.refreshNow()
        }

        statusBarController.onOpenPermissions = { [weak self] in
            self?.showOnboarding()
        }

        statusBarController.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }

        statusBarController.onCheckForUpdates = { [weak self] in
            self?.checkForUpdates(userInitiated: true, presentAlert: true)
        }

        statusBarController.onOpenAbout = { [weak self] in
            self?.showAboutWindow()
        }

        statusBarController.onReportIssue = { [weak self] in
            self?.reportIssue()
        }

        statusBarController.onQuit = {
            NSApp.terminate(nil)
        }

        onboardingController.onOpenSettings = { [weak self] in
            self?.permissionMonitor.promptSystemAccessibilityDialog()
            self?.permissionMonitor.openAccessibilitySettings()
        }

        onboardingController.onClose = { [weak self] in
            self?.permissionMonitor.setOnboardingMonitoringActive(false)
        }

        settingsController.viewModel.onUpdateShortcut = { [weak self] spec in
            self?.updateShortcut(spec) ?? false
        }
        settingsController.viewModel.onSuspendHotkeys = { [weak self] suspended in
            self?.setHotkeysSuspended(suspended)
        }
        settingsController.viewModel.onToggleIncludeMinimized = { [weak self] include in
            self?.setIncludeMinimized(include)
        }
        settingsController.viewModel.onToggleIncludeWindowlessApps = { [weak self] include in
            self?.setIncludeWindowlessApps(include)
        }
        settingsController.viewModel.onUpdateExcludedBundleIDs = { [weak self] bundleIDs in
            self?.setExcludedBundleIDs(bundleIDs)
        }
        settingsController.viewModel.onUpdateAppLabels = { [weak self] labels in
            self?.setAppLabels(labels)
        }
        settingsController.viewModel.onQuit = {
            NSApp.terminate(nil)
        }

        switcherPanel.onHoverIndex = { [weak self] index in
            self?.handleMouseHoverSelection(index: index)
        }
        switcherPanel.onClickIndex = { [weak self] index in
            self?.handleMouseClickSelection(index: index)
        }
        switcherPanel.onCloseIndex = { [weak self] index in
            self?.handleMouseCloseSelection(index: index)
        }
        switcherPanel.onOutsideClick = { [weak self] in
            self?.cancelActiveSession()
        }
    }

    private func applyFilterPreferences() {
        let config = WindowFilterConfig(
            includeMinimized: preferences.includeMinimized,
            includeWindowlessApps: preferences.includeWindowlessApps,
            excludedBundleIDs: Set(preferences.excludedBundleIDs)
        )
        windowMonitor.updateFilterConfig(config)
    }

    private func handlePermissionChanged(isTrusted: Bool) {
        statusBarController.updatePermissionState(
            isTrusted: isTrusted,
            isSuspectedStale: permissionMonitor.isSuspectedStaleSignature
        )

        if isTrusted {
            onboardingController.close()
            activateMonitoringAndHotkeys()
        } else {
            cancelActiveSession()
            hotkeyController.unregisterAll()
            windowMonitor.stop()
        }
    }

    private func activateMonitoringAndHotkeys() {
        windowMonitor.start()
        if !isHotkeySuspended {
            _ = hotkeyController.register(shortcut: preferences.shortcut)
        }
    }

    private func showOnboarding() {
        permissionMonitor.setOnboardingMonitoringActive(true)
        onboardingController.show(isSuspectedStaleSignature: permissionMonitor.isSuspectedStaleSignature)
    }

    // MARK: - Switcher Session Handling

    private func handleHotkeyAction(_ action: HotkeyController.Action) {
        guard permissionMonitor.refreshNow() else {
            showOnboarding()
            return
        }

        switch action {
        case .primaryForward:
            handleStepOrBegin(direction: .forward)
        case .primaryBackward:
            handleStepOrBegin(direction: .backward)
        case .moveForward:
            handleStepOnly(direction: .forward)
        case .moveBackward:
            handleStepOnly(direction: .backward)
        case .moveUp:
            handleVerticalStep(.up)
        case .moveDown:
            handleVerticalStep(.down)
        case .cancel:
            cancelActiveSession()
        }
    }

    private func handleStepOrBegin(direction: SwitcherSession.Direction) {
        if !session.isActive {
            #if DEBUG
            let hotkeyStart = CFAbsoluteTimeGetCurrent()
            #endif
            // Cancel any pending post-activation verification from a prior switch immediately.
            windowActivator.cancelPendingVerification()
            recentlyDismissedIDs.removeAll()

            let items = windowMonitor.currentWindows()
            let focusedID = windowMonitor.currentFocusedWindowID()

            let result = session.begin(
                items: items,
                direction: direction,
                quickTapEnabled: true,
                focusedContext: .known(focusedID)
            )
            switch result {
            case .armQuickTapTimer:
                hotkeyController.beginSessionTracking()
                armQuickTapTimer()
            case .showPanel:
                hotkeyController.beginSessionTracking()
                switcherPanel.show(items: session.items, selectedIndex: session.selectedIndex)
            default:
                break
            }

            #if DEBUG
            let hotkeyToBeginMs = (CFAbsoluteTimeGetCurrent() - hotkeyStart) * 1000.0
            NSLog("[TabHop DEBUG] hotkey -> handleStepOrBegin exit: %.2f ms (items=%d)", hotkeyToBeginMs, items.count)
            #endif

            // Defer Layer 3 reconciliation to the next main-loop turn so the hotkey-to-panel
            // hot path performs zero workspace enumeration before arming/showing the panel.
            DispatchQueue.main.async { [weak self] in
                self?.windowMonitor.reconcileOnPanelOpen()
            }
        } else {
            handleStepOnly(direction: direction)
        }
    }

    private func handleStepOnly(direction: SwitcherSession.Direction) {
        guard session.isActive else { return }
        let result = session.step(direction)
        switch result {
        case .showPanel:
            cancelQuickTapTimer()
            switcherPanel.show(items: session.items, selectedIndex: session.selectedIndex)
        case .selectionChanged:
            switcherPanel.update(items: session.items, selectedIndex: session.selectedIndex)
        default:
            break
        }
    }

    private func handleVerticalStep(_ direction: SwitcherSession.VerticalDirection) {
        guard session.isActive else { return }
        let result = session.stepVertical(direction, columns: switcherPanel.currentColumnCount)
        switch result {
        case .showPanel:
            cancelQuickTapTimer()
            switcherPanel.show(items: session.items, selectedIndex: session.selectedIndex)
        case .selectionChanged:
            switcherPanel.update(items: session.items, selectedIndex: session.selectedIndex)
        default:
            break
        }
    }

    private func handleMouseHoverSelection(index: Int) {
        guard session.isActive else { return }
        if session.select(index: index) == .selectionChanged {
            switcherPanel.update(items: session.items, selectedIndex: session.selectedIndex)
        }
    }

    private func handleMouseClickSelection(index: Int) {
        guard session.isActive else { return }
        _ = session.select(index: index)
        hotkeyController.endSessionTracking()
        handleModifiersReleased()
    }

    private func handleMouseCloseSelection(index: Int) {
        guard session.isActive, session.items.indices.contains(index) else { return }
        let target = session.items[index]
        recentlyDismissedIDs.insert(target.id)

        let result = session.removeItem(id: target.id)
        switch result {
        case .selectionChanged:
            if session.phase == .visible {
                switcherPanel.update(items: session.items, selectedIndex: session.selectedIndex)
            }
        case .cancel:
            cancelActiveSession()
        default:
            break
        }

        windowActivator.closeOrQuit(
            item: target,
            onAccessibilityDisabled: { [weak self] pid in
                self?.permissionMonitor.reportAPIDisabled(pid: pid)
            },
            onAccessibilityHealthy: { [weak self] in
                self?.permissionMonitor.reportHealthyAXCall()
            },
            onSettled: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.windowMonitor.reconcileOnPanelOpen()
                }
            }
        )
    }

    private func armQuickTapTimer() {
        cancelQuickTapTimer()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleQuickTapTimerFired()
            }
        }
        quickTapWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quickTapDelay, execute: workItem)
    }

    private func cancelQuickTapTimer() {
        quickTapWorkItem?.cancel()
        quickTapWorkItem = nil
    }

    private func handleQuickTapTimerFired() {
        quickTapWorkItem = nil
        guard session.quickTapTimerFired() == .showPanel else { return }
        switcherPanel.show(items: session.items, selectedIndex: session.selectedIndex)
    }

    private func handleModifiersReleased() {
        guard session.isActive else { return }
        cancelQuickTapTimer()
        recentlyDismissedIDs.removeAll()
        let result = session.commit()
        switcherPanel.hide()

        if case let .commit(target) = result {
            windowMonitor.optimisticallyPromoteToFront(target.id)
            windowActivator.activate(
                item: target,
                onAccessibilityDisabled: { [weak self] pid in
                    self?.permissionMonitor.reportAPIDisabled(pid: pid)
                },
                onAccessibilityHealthy: { [weak self] in
                    self?.permissionMonitor.reportHealthyAXCall()
                },
                onActivationFailed: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.windowMonitor.reconcileOnPanelOpen()
                    }
                },
                onAppReopened: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.windowMonitor.reconcileOnPanelOpen()
                    }
                }
            )
        }
    }

    private func cancelActiveSession() {
        cancelQuickTapTimer()
        recentlyDismissedIDs.removeAll()
        _ = session.cancel()
        hotkeyController.endSessionTracking()
        switcherPanel.hide()
    }

    private func handleWindowsUpdated(_ items: [WindowItem]) {
        guard session.isActive else { return }
        let filteredItems = recentlyDismissedIDs.isEmpty
            ? items
            : items.filter { !recentlyDismissedIDs.contains($0.id) }
        let result = session.updateItems(filteredItems)
        switch result {
        case .selectionChanged:
            if session.phase == .visible {
                switcherPanel.update(items: session.items, selectedIndex: session.selectedIndex)
            }
        case .cancel:
            cancelQuickTapTimer()
            hotkeyController.endSessionTracking()
            switcherPanel.hide()
        default:
            break
        }
    }
}
