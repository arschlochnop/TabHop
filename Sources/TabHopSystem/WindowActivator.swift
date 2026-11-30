import AppKit
import ApplicationServices
import Foundation
import TabHopCore

public final class WindowActivator: Sendable {
    private let registry: AXElementRegistry
    private let queue = DispatchQueue(label: "com.tabhop.window-activator", qos: .userInteractive)

    public init(registry: AXElementRegistry) {
        self.registry = registry
    }

    public func activate(
        windowID: WindowID,
        onAccessibilityDisabled: (@Sendable () -> Void)? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        queue.async { [registry, queue] in
            guard let target = registry.element(for: windowID) else {
                completion?(false)
                return
            }

            let windowElement = target.element
            let pid = target.pid
            AXUtilities.setTimeout(windowElement, seconds: 0.4)

            let wasMinimized = AXUtilities.copyBool(windowElement, attribute: kAXMinimizedAttribute) == true
            if wasMinimized {
                let err = AXUtilities.setBool(windowElement, attribute: kAXMinimizedAttribute, value: false)
                if err == .apiDisabled {
                    onAccessibilityDisabled?()
                    completion?(false)
                    return
                }
            }

            let raiseErr = AXUtilities.performAction(windowElement, action: kAXRaiseAction)
            if raiseErr == .apiDisabled {
                onAccessibilityDisabled?()
                completion?(false)
                return
            }

            _ = AXUtilities.setBool(windowElement, attribute: kAXMainAttribute, value: true)

            let appElement = AXUIElementCreateApplication(pid)
            AXUtilities.setTimeout(appElement, seconds: 0.4)
            _ = AXUtilities.setBool(appElement, attribute: kAXFrontmostAttribute, value: true)

            let activated: Bool
            if let runningApp = NSRunningApplication(processIdentifier: pid) {
                if runningApp.isHidden {
                    runningApp.unhide()
                }
                activated = runningApp.activate()
            } else {
                activated = false
            }

            _ = AXUtilities.performAction(windowElement, action: kAXRaiseAction)

            // Unminimizing animates asynchronously on macOS; perform one quick follow-up raise
            // so the restored window reliably claims top focus in multi-window apps.
            if wasMinimized {
                nonisolated(unsafe) let capturedWindow = windowElement
                queue.asyncAfter(deadline: .now() + 0.08) {
                    AXUtilities.setTimeout(capturedWindow, seconds: 0.3)
                    _ = AXUtilities.performAction(capturedWindow, action: kAXRaiseAction)
                    _ = AXUtilities.setBool(capturedWindow, attribute: kAXMainAttribute, value: true)
                }
            }

            completion?(activated || raiseErr == .success)
        }
    }
}
