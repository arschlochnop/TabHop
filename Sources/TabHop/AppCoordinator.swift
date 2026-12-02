import AppKit
import TabHopCore
import TabHopSystem

@MainActor
final class AppCoordinator {
    private static let quickTapDelay: TimeInterval = 0.15

    private let preferencesStore = PreferencesStore()
    private let loginItemManager = LoginItemManager()
    private let permissionMonitor = AccessibilityPermissionMonitor()
    private let windowMonitor = WindowMonitor()
    private lazy var windowActivator = WindowActivator(registry: windowMonitor.registry, bridge: windowMonitor.bridge)
    private let hotkeyController = HotkeyController()
    private let statusBarController = StatusBarController()
    private let onboardingController = OnboardingWindowController()
    private let settingsController = SettingsWindowController()
    private lazy var switcherPanel = SwitcherPanelController { [weak self] pid in
        self?.windowMonitor.icon(forPID: pid)
    }

    private var preferences: AppPreferences = AppPreferences()
    private var session = SwitcherSession()
    private var quickTapWorkItem: DispatchWorkItem?
    private var activeAppObserver: NSObjectProtocol?
    private var isHotkeySuspended = false

    func start() {
        preferences = preferencesStore.load()
        preferences.launchAtLogin = loginItemManager.isEnabled
        applyFilterPreferences()
        statusBarController.updateShortcutDisplay(ShortcutFormatter.displayString(for: preferences.shortcut))

        wireCallbacks()

        let trusted = permissionMonitor.refreshNow()
        statusBarController.updatePermissionState(
            isTrusted: trusted,
            isSuspectedStale: permissionMonitor.isSuspectedStaleSignature
        )
        statusBarController.updateFullModeAvailability(isAvailable: windowMonitor.isFullModeAvailable)
        settingsController.viewModel.isFullModeAvailable = windowMonitor.isFullModeAvailable

        if trusted {
            activateMonitoringAndHotkeys()
        } else if !LoginItemManager.wasLaunchedAsLoginItem() {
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

    // MARK: - Preferences API (used by Settings UI)

    func currentPreferences() -> AppPreferences {
        var copy = preferences
        copy.launchAtLogin = loginItemManager.isEnabled
        return copy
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

    func setLaunchAtLogin(_ enabled: Bool) throws {
        try loginItemManager.setEnabled(enabled)
        preferences.launchAtLogin = loginItemManager.isEnabled
        preferencesStore.save(preferences)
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
        settingsController.viewModel.onToggleLaunchAtLogin = { [weak self] enabled in
            try self?.setLaunchAtLogin(enabled)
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
        settingsController.viewModel.onQuit = {
            NSApp.terminate(nil)
        }

        switcherPanel.onHoverIndex = { [weak self] index in
            self?.handleMouseHoverSelection(index: index)
        }
        switcherPanel.onClickIndex = { [weak self] index in
            self?.handleMouseClickSelection(index: index)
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

    private func openSettingsWindow() {
        settingsController.show(preferences: currentPreferences())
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

            // Item 9: Defer Layer 3 reconciliation to the next main-loop turn so the hotkey-to-panel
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
        _ = session.cancel()
        hotkeyController.endSessionTracking()
        switcherPanel.hide()
    }

    private func handleWindowsUpdated(_ items: [WindowItem]) {
        guard session.isActive else { return }
        let result = session.updateItems(items)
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
