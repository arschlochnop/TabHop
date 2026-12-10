import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import TabHopCore
import TabHopPrivateAPI

public final class WindowActivator: @unchecked Sendable {
    private struct VerificationState: @unchecked Sendable {
        var generation: UInt64 = 0
        var workItem: DispatchWorkItem?
        var spaceObserver: NSObjectProtocol?
    }

    private static let sameSpaceVerifyDelay: TimeInterval = 0.15
    private static let postSpaceSwitchVerifyDelay: TimeInterval = 0.15
    private static let crossSpaceFallbackCap: TimeInterval = 1.0

    private let registry: AXElementRegistry
    private let bridge: any WindowServerBridge
    private let queue = DispatchQueue(label: "com.tabhop.window-activator", qos: .userInteractive)
    private let verificationLock = OSAllocatedUnfairLock(initialState: VerificationState())

    public init(registry: AXElementRegistry, bridge: any WindowServerBridge) {
        self.registry = registry
        self.bridge = bridge
    }

    /// Cancels any in-flight post-activation verification / retry (e.g. when the user starts a new
    /// switcher session or rapidly switches between windows).
    public func cancelPendingVerification() {
        var workItem: DispatchWorkItem?
        var observer: NSObjectProtocol?
        verificationLock.withLockUnchecked { state in
            state.generation &+= 1
            workItem = state.workItem
            observer = state.spaceObserver
            state.workItem = nil
            state.spaceObserver = nil
        }
        workItem?.cancel()
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    public func activate(
        item: WindowItem,
        onAccessibilityDisabled: (@Sendable (pid_t) -> Void)? = nil,
        onAccessibilityHealthy: (@Sendable () -> Void)? = nil,
        onActivationFailed: (@Sendable () -> Void)? = nil,
        onAppReopened: (@Sendable () -> Void)? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        cancelPendingVerification()
        let generation = verificationLock.withLock { state -> UInt64 in
            state.generation &+= 1
            return state.generation
        }

        // Windowless app entry: behave like clicking the app's Dock icon via public APIs only
        // (reopen + activate), letting the app decide how to show or create its window without
        // touching any collapsed/ordered-out window handles.
        if item.isAppEntry {
            queue.async {
                let runningApp = NSRunningApplication(processIdentifier: item.pid)
                if runningApp?.isHidden == true {
                    runningApp?.unhide()
                }
                let appURL = runningApp?.bundleURL
                    ?? item.bundleIdentifier.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }

                let notifyAfterReopen: @Sendable (Bool) -> Void = { ok in
                    completion?(ok)
                    if let onAppReopened {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            onAppReopened()
                        }
                    }
                }

                let bringAppFrontmost: @Sendable () -> Bool = {
                    let appElement = AXUIElementCreateApplication(item.pid)
                    AXUtilities.setTimeout(appElement, seconds: 0.4)
                    let err = AXUtilities.setBool(appElement, attribute: kAXFrontmostAttribute, value: true)
                    if err == .apiDisabled {
                        onAccessibilityDisabled?(item.pid)
                    } else if err == .success {
                        onAccessibilityHealthy?()
                    }
                    let activated = runningApp?.activate() ?? false
                    return activated || err == .success
                }

                if let appURL {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    config.hides = false
                    config.createsNewApplicationInstance = false
                    NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                        // Under macOS 14+ cooperative activation, a non-activating panel calling
                        // openApplication delivers the Dock-reopen (`rapp`) event so the app shows
                        // its window, while kAXFrontmostAttribute + activate ensures keyboard focus
                        // transfers cleanly to the reopened app without touching any window handles.
                        let frontOK = bringAppFrontmost()
                        notifyAfterReopen(error == nil || frontOK)
                    }
                } else {
                    let ok = bringAppFrontmost()
                    notifyAfterReopen(ok)
                }
            }
            return
        }

        queue.async { [weak self, registry, bridge, queue] in
            guard let self else { return }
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
                        onAccessibilityDisabled?(pid)
                        completion?(false)
                        return
                    }
                    if err == .success {
                        onAccessibilityHealthy?()
                    }
                }
            }

            let wasMinimized = detectedMinimized
            let isCrossSpace = !item.spaceLocation.isOnCurrentSpace
            nonisolated(unsafe) let capturedWindowElement = windowElement

            let performFocus: @Sendable () -> Bool = {
                // Full-mode cross-space & fullscreen-safe activation via isolated WindowServerBridge.
                if bridge.isFullModeAvailable, let wid = windowNumber, wid != 0 {
                    if bridge.focusWindow(pid: pid, windowID: wid, axElement: capturedWindowElement) {
                        return true
                    }
                }
                return Self.performPublicFallbackFocus(
                    pid: pid,
                    windowElement: capturedWindowElement,
                    onAccessibilityDisabled: onAccessibilityDisabled,
                    onAccessibilityHealthy: onAccessibilityHealthy
                )
            }

            let finishAndVerify: @Sendable (Bool) -> Void = { [weak self] ok in
                completion?(ok)
                guard let self else { return }
                self.schedulePostActivationVerification(
                    generation: generation,
                    pid: pid,
                    windowNumber: windowNumber,
                    windowElement: capturedWindowElement,
                    isCrossSpace: isCrossSpace,
                    onAccessibilityDisabled: onAccessibilityDisabled,
                    onAccessibilityHealthy: onAccessibilityHealthy,
                    onActivationFailed: onActivationFailed
                )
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
                    finishAndVerify(ok)
                }
            } else {
                let ok = performFocus()
                if wasMinimized {
                    queue.asyncAfter(deadline: .now() + 0.08) {
                        _ = performFocus()
                    }
                }
                finishAndVerify(ok)
            }
        }
    }

    // MARK: - Item 10: Post-Activation Verification & Graduated Retry

    private func schedulePostActivationVerification(
        generation: UInt64,
        pid: pid_t,
        windowNumber: CGWindowID?,
        windowElement: AXUIElement?,
        isCrossSpace: Bool,
        onAccessibilityDisabled: (@Sendable (pid_t) -> Void)?,
        onAccessibilityHealthy: (@Sendable () -> Void)?,
        onActivationFailed: (@Sendable () -> Void)?
    ) {
        nonisolated(unsafe) let capturedElement = windowElement

        guard isCurrentGeneration(generation) else { return }

        if !isCrossSpace {
            scheduleVerificationWorkItem(
                generation: generation,
                delay: Self.sameSpaceVerifyDelay
            ) { [weak self] in
                self?.verifyAndRetryIfNeeded(
                    generation: generation,
                    pid: pid,
                    windowNumber: windowNumber,
                    windowElement: capturedElement,
                    allowRetry: true,
                    onAccessibilityDisabled: onAccessibilityDisabled,
                    onAccessibilityHealthy: onAccessibilityHealthy,
                    onActivationFailed: onActivationFailed
                )
            }
            return
        }

        // Cross-Space / Fullscreen target: event-driven wait for activeSpaceDidChangeNotification
        // (+ 150ms settle), backed by a 1.0s cap in case macOS doesn't emit a space change.
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.removeSpaceObserver(for: generation)
            self.scheduleVerificationWorkItem(
                generation: generation,
                delay: Self.postSpaceSwitchVerifyDelay
            ) { [weak self] in
                self?.verifyAndRetryIfNeeded(
                    generation: generation,
                    pid: pid,
                    windowNumber: windowNumber,
                    windowElement: capturedElement,
                    allowRetry: true,
                    onAccessibilityDisabled: onAccessibilityDisabled,
                    onAccessibilityHealthy: onAccessibilityHealthy,
                    onActivationFailed: onActivationFailed
                )
            }
        }

        let fallbackItem = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            self.removeSpaceObserver(for: generation)
            self.verifyAndRetryIfNeeded(
                generation: generation,
                pid: pid,
                windowNumber: windowNumber,
                windowElement: capturedElement,
                allowRetry: true,
                onAccessibilityDisabled: onAccessibilityDisabled,
                onAccessibilityHealthy: onAccessibilityHealthy,
                onActivationFailed: onActivationFailed
            )
        }

        var installed = false
        verificationLock.withLockUnchecked { state in
            guard state.generation == generation else { return }
            state.workItem?.cancel()
            if let oldObs = state.spaceObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(oldObs)
            }
            state.spaceObserver = observer
            state.workItem = fallbackItem
            installed = true
        }
        if installed {
            queue.asyncAfter(deadline: .now() + Self.crossSpaceFallbackCap, execute: fallbackItem)
        } else {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    private func verifyAndRetryIfNeeded(
        generation: UInt64,
        pid: pid_t,
        windowNumber: CGWindowID?,
        windowElement: AXUIElement?,
        allowRetry: Bool,
        onAccessibilityDisabled: (@Sendable (pid_t) -> Void)?,
        onAccessibilityHealthy: (@Sendable () -> Void)?,
        onActivationFailed: (@Sendable () -> Void)?
    ) {
        guard isCurrentGeneration(generation) else { return }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if frontPID != pid {
            if allowRetry {
                _ = Self.performPublicFallbackFocus(
                    pid: pid,
                    windowElement: windowElement,
                    onAccessibilityDisabled: onAccessibilityDisabled,
                    onAccessibilityHealthy: onAccessibilityHealthy
                )
                nonisolated(unsafe) let capturedElement = windowElement
                scheduleVerificationWorkItem(generation: generation, delay: Self.sameSpaceVerifyDelay) { [weak self] in
                    self?.verifyAndRetryIfNeeded(
                        generation: generation,
                        pid: pid,
                        windowNumber: windowNumber,
                        windowElement: capturedElement,
                        allowRetry: false,
                        onAccessibilityDisabled: onAccessibilityDisabled,
                        onAccessibilityHealthy: onAccessibilityHealthy,
                        onActivationFailed: onActivationFailed
                    )
                }
            } else {
                onActivationFailed?()
            }
            return
        }

        // Frontmost app matches; now verify the target window itself is focused.
        if isTargetWindowFocused(pid: pid, windowNumber: windowNumber, windowElement: windowElement) {
            onAccessibilityHealthy?()
            return
        }

        if allowRetry {
            // App is already frontmost, only the focused window differs -> lightweight raise only.
            if let windowElement {
                AXUtilities.setTimeout(windowElement, seconds: 0.35)
                _ = AXUtilities.setBool(windowElement, attribute: kAXMainAttribute, value: true)
                let raiseErr = AXUtilities.performAction(windowElement, action: kAXRaiseAction)
                if raiseErr == .apiDisabled {
                    onAccessibilityDisabled?(pid)
                    return
                }
                if raiseErr == .success {
                    onAccessibilityHealthy?()
                }
            } else if bridge.isFullModeAvailable, let wid = windowNumber, wid != 0 {
                _ = bridge.focusWindow(pid: pid, windowID: wid, axElement: nil)
            }

            nonisolated(unsafe) let capturedElement = windowElement
            scheduleVerificationWorkItem(generation: generation, delay: Self.sameSpaceVerifyDelay) { [weak self] in
                self?.verifyAndRetryIfNeeded(
                    generation: generation,
                    pid: pid,
                    windowNumber: windowNumber,
                    windowElement: capturedElement,
                    allowRetry: false,
                    onAccessibilityDisabled: onAccessibilityDisabled,
                    onAccessibilityHealthy: onAccessibilityHealthy,
                    onActivationFailed: onActivationFailed
                )
            }
        } else {
            onActivationFailed?()
        }
    }

    private func isTargetWindowFocused(
        pid: pid_t,
        windowNumber: CGWindowID?,
        windowElement: AXUIElement?
    ) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        AXUtilities.setTimeout(appEl, seconds: 0.25)
        let (_, focused) = AXUtilities.copyElement(appEl, attribute: kAXFocusedWindowAttribute)
        let candidate = focused ?? AXUtilities.copyElement(appEl, attribute: kAXMainWindowAttribute).1
        guard let candidate else { return false }

        if let windowNumber, windowNumber != 0, let focusedWid = bridge.windowID(for: candidate) {
            return focusedWid == windowNumber
        }
        if let windowElement {
            return CFEqual(candidate, windowElement)
        }
        return true
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        verificationLock.withLock { $0.generation == generation }
    }

    private func removeSpaceObserver(for generation: UInt64) {
        var observer: NSObjectProtocol?
        verificationLock.withLockUnchecked { state in
            guard state.generation == generation else { return }
            observer = state.spaceObserver
            state.spaceObserver = nil
        }
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    private func scheduleVerificationWorkItem(
        generation: UInt64,
        delay: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) {
        let item = DispatchWorkItem(block: action)
        var installed = false
        verificationLock.withLockUnchecked { state in
            guard state.generation == generation else { return }
            state.workItem?.cancel()
            state.workItem = item
            installed = true
        }
        if installed {
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private static func performPublicFallbackFocus(
        pid: pid_t,
        windowElement: AXUIElement?,
        onAccessibilityDisabled: (@Sendable (pid_t) -> Void)?,
        onAccessibilityHealthy: (@Sendable () -> Void)?
    ) -> Bool {
        var raiseSuccess = false
        if let windowElement {
            AXUtilities.setTimeout(windowElement, seconds: 0.4)
            let raiseErr = AXUtilities.performAction(windowElement, action: kAXRaiseAction)
            if raiseErr == .apiDisabled {
                onAccessibilityDisabled?(pid)
                return false
            }
            raiseSuccess = (raiseErr == .success)
            if raiseSuccess {
                onAccessibilityHealthy?()
            }
            _ = AXUtilities.setBool(windowElement, attribute: kAXMainAttribute, value: true)
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUtilities.setTimeout(appElement, seconds: 0.4)
        _ = AXUtilities.setBool(appElement, attribute: kAXFrontmostAttribute, value: true)

        let activated = NSRunningApplication(processIdentifier: pid)?.activate() ?? false
        if let windowElement {
            _ = AXUtilities.performAction(windowElement, action: kAXRaiseAction)
        }
        return activated || raiseSuccess
    }

    // MARK: - In-Switcher Close Window / Quit App

    /// Closes a normal window via its public AX close button (`kAXCloseButtonAttribute` → `kAXPressAction`),
    /// or gracefully terminates the application (`terminate()`) when `item.isAppEntry` is `true`.
    public func closeOrQuit(
        item: WindowItem,
        onAccessibilityDisabled: (@Sendable (pid_t) -> Void)? = nil,
        onAccessibilityHealthy: (@Sendable () -> Void)? = nil,
        onSettled: (@Sendable () -> Void)? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        queue.async { [registry, bridge] in
            let notifySettled: @Sendable (Bool) -> Void = { ok in
                completion?(ok)
                if let onSettled {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        onSettled()
                    }
                }
            }

            if item.isAppEntry {
                let ok = NSRunningApplication(processIdentifier: item.pid)?.terminate() ?? false
                notifySettled(ok)
                return
            }

            let handle = registry.element(for: item.id)
            let pid = handle?.pid ?? item.pid
            var targetElement = handle?.element

            if targetElement == nil, let expectedWid = item.windowNumber {
                let appElement = AXUIElementCreateApplication(pid)
                AXUtilities.setTimeout(appElement, seconds: 0.4)
                let (winErr, axWindows) = AXUtilities.copyElementArray(appElement, attribute: kAXWindowsAttribute)
                if winErr == .apiDisabled {
                    onAccessibilityDisabled?(pid)
                    notifySettled(false)
                    return
                }
                for candidate in axWindows {
                    if let wid = bridge.windowID(for: candidate), wid == CGWindowID(expectedWid) {
                        targetElement = candidate
                        break
                    }
                }
            }

            guard let windowElement = targetElement else {
                notifySettled(false)
                return
            }

            AXUtilities.setTimeout(windowElement, seconds: 0.4)
            let (btnErr, closeButton) = AXUtilities.copyElement(windowElement, attribute: kAXCloseButtonAttribute)
            if btnErr == .apiDisabled {
                onAccessibilityDisabled?(pid)
                notifySettled(false)
                return
            }
            guard let closeButton else {
                notifySettled(false)
                return
            }

            AXUtilities.setTimeout(closeButton, seconds: 0.4)
            let pressErr = AXUtilities.performAction(closeButton, action: kAXPressAction)
            if pressErr == .apiDisabled {
                onAccessibilityDisabled?(pid)
                notifySettled(false)
                return
            }
            if pressErr == .success {
                onAccessibilityHealthy?()
            }
            notifySettled(pressErr == .success)
        }
    }
}
