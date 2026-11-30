import AppKit
import TabHopCore
import TabHopSystem

@MainActor
final class AppCoordinator {
    private let permissionMonitor = AccessibilityPermissionMonitor()
    private let windowMonitor = WindowMonitor()
    private lazy var windowActivator = WindowActivator(registry: windowMonitor.registry)
    private let hotkeyController = HotkeyController()
    private let statusBarController = StatusBarController()
    private let onboardingController = OnboardingWindowController()
    private lazy var switcherPanel = SwitcherPanelController { [weak self] pid in
        self?.windowMonitor.icon(forPID: pid)
    }

    private var session = SwitcherSession()
    private var activeAppObserver: NSObjectProtocol?

    func start() {
        wireCallbacks()

        let trusted = permissionMonitor.refreshNow()
        statusBarController.updatePermissionState(isTrusted: trusted)

        if trusted {
            activateMonitoringAndHotkeys()
        } else {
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
        if let activeAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activeAppObserver)
            self.activeAppObserver = nil
        }
        hotkeyController.unregisterAll()
        windowMonitor.stop()
        switcherPanel.hide()
    }

    private func wireCallbacks() {
        permissionMonitor.onStatusChanged = { [weak self] trusted in
            self?.handlePermissionChanged(isTrusted: trusted)
        }

        windowMonitor.onWindowsChanged = { [weak self] items in
            Task { @MainActor [weak self] in
                self?.handleWindowsUpdated(items)
            }
        }

        windowMonitor.onAccessibilityDisabled = { [weak self] in
            Task { @MainActor [weak self] in
                self?.permissionMonitor.refreshNow()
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
            self?.showPhase1SettingsPlaceholder()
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
    }

    private func handlePermissionChanged(isTrusted: Bool) {
        statusBarController.updatePermissionState(isTrusted: isTrusted)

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
        _ = hotkeyController.register(shortcut: .defaultShortcut)
    }

    private func showOnboarding() {
        permissionMonitor.setOnboardingMonitoringActive(true)
        onboardingController.show()
    }

    private func showPhase1SettingsPlaceholder() {
        let alert = NSAlert()
        alert.messageText = "TabHop 设置"
        alert.informativeText = "设置窗口将在第二阶段实现。当前快捷键为 ⌥Tab（反向 ⌥⇧Tab）。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好的")
        NSApp.activate()
        alert.runModal()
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
        case .cancel:
            cancelActiveSession()
        }
    }

    private func handleStepOrBegin(direction: SwitcherSession.Direction) {
        if !session.isActive {
            let items = windowMonitor.currentWindows()
            // Phase 1 shows the panel immediately; Phase 2 enables the 150ms quick-tap threshold.
            let result = session.begin(items: items, direction: direction, quickTapEnabled: false)
            if result == .showPanel {
                hotkeyController.beginSessionTracking()
                switcherPanel.show(items: session.items, selectedIndex: session.selectedIndex)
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
            switcherPanel.show(items: session.items, selectedIndex: session.selectedIndex)
        case .selectionChanged:
            switcherPanel.update(items: session.items, selectedIndex: session.selectedIndex)
        default:
            break
        }
    }

    private func handleModifiersReleased() {
        guard session.isActive else { return }
        let result = session.commit()
        switcherPanel.hide()

        if case let .commit(target) = result {
            windowMonitor.optimisticallyPromoteToFront(target.id)
            windowActivator.activate(
                windowID: target.id,
                onAccessibilityDisabled: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.permissionMonitor.refreshNow()
                    }
                }
            )
        }
    }

    private func cancelActiveSession() {
        _ = session.cancel()
        hotkeyController.endSessionTracking()
        switcherPanel.hide()
    }

    private func handleWindowsUpdated(_ items: [WindowItem]) {
        guard session.isActive else { return }
        let result = session.updateItems(items)
        switch result {
        case .selectionChanged:
            switcherPanel.update(items: session.items, selectedIndex: session.selectedIndex)
        case .cancel:
            hotkeyController.endSessionTracking()
            switcherPanel.hide()
        default:
            break
        }
    }
}
