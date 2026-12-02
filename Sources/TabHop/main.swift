import AppKit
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
    private var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Defer AppCoordinator (and NSStatusItem) creation until after NSApp finishes launching
        // so macOS 26 ControlCenter/MenuBar properly places the status item in the menu bar.
        let coord = AppCoordinator()
        coordinator = coord
        coord.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator?.handleAppReopen()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
