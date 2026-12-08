import AppKit
import MacAppShell
#if DEBUG
import TabHopSystem
#endif

#if DEBUG
if CommandLine.arguments.contains("--dump-windows") {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    WindowDiagnostics.dumpCandidateWindows()
    exit(0)
}
#endif

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let singleInstanceGuard = SingleInstanceGuard()
    private var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let skipDuplicateCheck: Bool = {
            #if DEBUG
            return CommandLine.arguments.contains("--allow-multiple")
            #else
            return false
            #endif
        }()

        if !skipDuplicateCheck && singleInstanceGuard.terminateIfDuplicate() {
            return
        }

        // Defer AppCoordinator (and NSStatusItem) creation until after NSApp finishes launching
        // so macOS 26 ControlCenter/MenuBar properly places the status item in the menu bar.
        let coord = AppCoordinator(singleInstanceGuard: singleInstanceGuard)
        coordinator = coord
        installStandardMainMenu()
        coord.start()

        if !skipDuplicateCheck {
            singleInstanceGuard.observeActivationRequests { [weak self] in
                self?.coordinator?.handleAppReopen()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator?.handleAppReopen()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }

    // MARK: - Standard macOS Menus (ensures ⌘, / ⌘W / ⌘M / ⌘C / ⌘V / ⌘Q work in Settings & About windows)

    private func installStandardMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: AppShellConfig.metadata.appName)
        appMenu.addItem(
            withTitle: "关于 \(AppShellConfig.metadata.appName)",
            action: #selector(handleMenuAbout),
            keyEquivalent: ""
        )
        appMenu.addItem(
            withTitle: "检查更新…",
            action: #selector(handleMenuCheckForUpdates),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "设置…",
            action: #selector(handleMenuOpenSettings),
            keyEquivalent: ","
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 \(AppShellConfig.metadata.appName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        for item in appMenu.items where item.action != #selector(NSApplication.terminate(_:)) && !item.isSeparatorItem {
            item.target = self
        }
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit Menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        // Help Menu
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "帮助")
        let homepageItem = NSMenuItem(
            title: "GitHub 主页",
            action: #selector(handleMenuOpenHomepage),
            keyEquivalent: ""
        )
        homepageItem.target = self
        helpMenu.addItem(homepageItem)

        let issueItem = NSMenuItem(
            title: "反馈问题…",
            action: #selector(handleMenuReportIssue),
            keyEquivalent: ""
        )
        issueItem.target = self
        helpMenu.addItem(issueItem)
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = helpMenu
    }

    @objc private func handleMenuAbout() {
        coordinator?.showAboutWindow()
    }

    @objc private func handleMenuCheckForUpdates() {
        coordinator?.checkForUpdates(userInitiated: true, presentAlert: true)
    }

    @objc private func handleMenuOpenSettings() {
        coordinator?.openSettingsWindow()
    }

    @objc private func handleMenuOpenHomepage() {
        if let url = AppShellConfig.metadata.homepageURL {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func handleMenuReportIssue() {
        coordinator?.reportIssue()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
