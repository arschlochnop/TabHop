import AppKit

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var isPermissionTrusted = true
    private var isSuspectedStalePermission = false
    private var isFullModeAvailable = true
    private var shortcutDisplayText = "⌥Tab"

    var onOpenPermissions: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onOpenAbout: (() -> Void)?
    var onReportIssue: (() -> Void)?
    var onQuit: (() -> Void)?
    var onMenuWillOpen: (() -> Void)?

    override init() {
        // Use standard squareLength and avoid setting a custom autosaveName:
        // on macOS 26 ControlCenter, custom autosaveName entries can conflict with
        // StatusKit layout state and park the icon off-screen.
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        statusItem.isVisible = true
        menu.delegate = self
        statusItem.menu = menu
        updatePermissionState(isTrusted: true)
    }

    func updateShortcutDisplay(_ text: String) {
        shortcutDisplayText = text
        refreshToolTip()
    }

    func updateFullModeAvailability(isAvailable: Bool) {
        guard isFullModeAvailable != isAvailable else { return }
        isFullModeAvailable = isAvailable
        refreshToolTip()
        rebuildMenu()
    }

    func updatePermissionState(isTrusted: Bool, isSuspectedStale: Bool = false) {
        isPermissionTrusted = isTrusted
        isSuspectedStalePermission = !isTrusted && isSuspectedStale
        if let button = statusItem.button {
            button.image = isTrusted
                ? StatusBarIcon.makeNormalIcon()
                : StatusBarIcon.makePermissionWarningIcon()
        }
        refreshToolTip()
        rebuildMenu()
    }

    private func refreshToolTip() {
        if !isPermissionTrusted {
            statusItem.button?.toolTip = isSuspectedStalePermission
                ? "TabHop — 辅助功能权限可能已失效，请重新添加"
                : "TabHop — 需要辅助功能权限"
        } else if !isFullModeAvailable {
            statusItem.button?.toolTip = "TabHop — 当前系统上完整模式不可用"
        } else {
            statusItem.button?.toolTip = "TabHop — 按 \(shortcutDisplayText) 切换窗口"
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        onMenuWillOpen?()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        if !isPermissionTrusted {
            let permissionTitle = isSuspectedStalePermission
                ? "⚠ 辅助功能权限可能已失效（点击修复）"
                : "⚠ 需要辅助功能权限（点击授权）"
            let permissionItem = NSMenuItem(
                title: permissionTitle,
                action: #selector(handleOpenPermissions),
                keyEquivalent: ""
            )
            permissionItem.target = self
            menu.addItem(permissionItem)
            menu.addItem(.separator())
        }

        if !isFullModeAvailable {
            let degradedItem = NSMenuItem(
                title: "当前系统上完整模式不可用",
                action: nil,
                keyEquivalent: ""
            )
            degradedItem.isEnabled = false
            menu.addItem(degradedItem)
            menu.addItem(.separator())
        }

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updateItem = NSMenuItem(
            title: "检查更新…",
            action: #selector(handleCheckForUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        menu.addItem(updateItem)

        let aboutItem = NSMenuItem(
            title: "关于 \(AppShellConfig.metadata.appName)",
            action: #selector(handleOpenAbout),
            keyEquivalent: ""
        )
        aboutItem.target = self
        menu.addItem(aboutItem)

        let reportItem = NSMenuItem(
            title: "反馈问题…",
            action: #selector(handleReportIssue),
            keyEquivalent: ""
        )
        reportItem.target = self
        menu.addItem(reportItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 \(AppShellConfig.metadata.appName)",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleOpenPermissions() {
        onOpenPermissions?()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings?()
    }

    @objc private func handleCheckForUpdates() {
        onCheckForUpdates?()
    }

    @objc private func handleOpenAbout() {
        onOpenAbout?()
    }

    @objc private func handleReportIssue() {
        onReportIssue?()
    }

    @objc private func handleQuit() {
        onQuit?()
    }
}
