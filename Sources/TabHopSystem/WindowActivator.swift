import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import TabHopCore
import TabHopPrivateAPI

public final class WindowActivator: Sendable {
    private let registry: AXElementRegistry
    private let bridge: any WindowServerBridge
    private let queue = DispatchQueue(label: "com.tabhop.window-activator", qos: .userInteractive)

    public init(registry: AXElementRegistry, bridge: any WindowServerBridge) {
        self.registry = registry
        self.bridge = bridge
    }

    public func activate(
        item: WindowItem,
        onAccessibilityDisabled: (@Sendable () -> Void)? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        queue.async { [registry, bridge, queue] in
            let handle = registry.element(for: item.id)
            let pid = handle?.pid ?? item.pid
            let windowElement = handle?.element
            let windowNumber: CGWindowID? = handle?.windowNumber ?? item.windowNumber.map { CGWindowID($0) }

            let runningApp = NSRunningApplication(processIdentifier: pid)
            let wasHidden = runningApp?.isHidden ?? item.isAppHidden
            if wasHidden {
                runningApp?.unhide()
            }

            var detectedMinimized = item.isMinimized
            if let windowElement {
                AXUtilities.setTimeout(windowElement, seconds: 0.4)
                if AXUtilities.copyBool(windowElement, attribute: kAXMinimizedAttribute) == true {
                    detectedMinimized = true
                    let err = AXUtilities.setBool(windowElement, attribute: kAXMinimizedAttribute, value: false)
                    if err == .apiDisabled {
                        onAccessibilityDisabled?()
                        completion?(false)
                        return
                    }
                }
            }

            let wasMinimized = detectedMinimized
            nonisolated(unsafe) let capturedWindowElement = windowElement

            let performFocus: @Sendable () -> Bool = {
                // Full-mode cross-space & fullscreen-safe activation via isolated WindowServerBridge.
                if bridge.isFullModeAvailable, let wid = windowNumber, wid != 0 {
                    if bridge.focusWindow(pid: pid, windowID: wid, axElement: capturedWindowElement) {
                        return true
                    }
                }

                // Public-API fallback activation sequence.
                var raiseSuccess = false
                if let capturedWindowElement {
                    AXUtilities.setTimeout(capturedWindowElement, seconds: 0.4)
                    let raiseErr = AXUtilities.performAction(capturedWindowElement, action: kAXRaiseAction)
                    if raiseErr == .apiDisabled {
                        onAccessibilityDisabled?()
                        return false
                    }
                    raiseSuccess = (raiseErr == .success)
                    _ = AXUtilities.setBool(capturedWindowElement, attribute: kAXMainAttribute, value: true)
                }

                let appElement = AXUIElementCreateApplication(pid)
                AXUtilities.setTimeout(appElement, seconds: 0.4)
                _ = AXUtilities.setBool(appElement, attribute: kAXFrontmostAttribute, value: true)

                let activated = NSRunningApplication(processIdentifier: pid)?.activate() ?? false
                if let capturedWindowElement {
                    _ = AXUtilities.performAction(capturedWindowElement, action: kAXRaiseAction)
                }
                return activated || raiseSuccess
            }

            if wasHidden {
                // Give macOS a brief moment after unhide() to remap windows before focusing.
                queue.asyncAfter(deadline: .now() + 0.04) {
                    let ok = performFocus()
                    if wasMinimized {
                        queue.asyncAfter(deadline: .now() + 0.08) {
                            _ = performFocus()
                        }
                    }
                    completion?(ok)
                }
            } else {
                let ok = performFocus()
                if wasMinimized {
                    queue.asyncAfter(deadline: .now() + 0.08) {
                        _ = performFocus()
                    }
                }
                completion?(ok)
            }
        }
    }
}
