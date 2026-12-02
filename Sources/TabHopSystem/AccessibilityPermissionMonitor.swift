import AppKit
import ApplicationServices
import Foundation
import os
import TabHopCore

/// Monitors macOS Accessibility trust state with zero idle polling.
/// Relies on `com.apple.accessibility.api` distributed notifications plus event-driven re-checks.
/// Only runs a short timer while the onboarding window is explicitly open awaiting grant.
/// Also detects the macOS TCC "stale signature" state (`AXIsProcessTrusted() == true` while real
/// AX calls fail with `.apiDisabled` across multiple apps) and verifies recovery with a live AX probe.
@MainActor
public final class AccessibilityPermissionMonitor {
    public private(set) var isTrusted: Bool
    public private(set) var isSuspectedStaleSignature: Bool = false
    public var onStatusChanged: ((Bool) -> Void)?

    private let healthLock = OSAllocatedUnfairLock(initialState: AccessibilityPermissionHealthTracker())
    private var distributedObserver: NSObjectProtocol?
    private var onboardingTimer: Timer?
    private var debounceWorkItem: DispatchWorkItem?

    public init() {
        self.isTrusted = AXIsProcessTrusted()
        startObservingDistributedNotification()
    }

    isolated deinit {
        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
        }
        onboardingTimer?.invalidate()
        debounceWorkItem?.cancel()
    }

    /// Thread-safe hook called when an AX operation against `pid` returns `.apiDisabled`.
    /// Requires ≥ 3 consecutive `.apiDisabled` errors from ≥ 2 distinct PIDs before flagging
    /// stale-signature state, avoiding false positives from a single misbehaving app.
    public nonisolated func reportAPIDisabled(pid: pid_t) {
        let transitionedToStale = healthLock.withLock { tracker in
            tracker.recordAPIDisabled(pid: pid)
        }
        if transitionedToStale {
            Task { @MainActor [weak self] in
                self?.enterSuspectedStaleState()
            }
        } else if !AXIsProcessTrusted() {
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
    }

    /// Thread-safe fast-path hook called when a real AX operation succeeds (non-`.apiDisabled`).
    /// Clears any transient `.apiDisabled` streak in O(1) without hopping to the main actor
    /// unless recovering from suspected-stale state.
    public nonisolated func reportHealthyAXCall() {
        let recoveredFromStale = healthLock.withLock { tracker -> Bool in
            guard tracker.consecutiveAPIDisabledCount > 0 || tracker.isSuspectedStale else {
                return false
            }
            return tracker.recordHealthyAXCall()
        }
        if recoveredFromStale {
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
    }

    @discardableResult
    public func refreshNow() -> Bool {
        let rawTrusted = AXIsProcessTrusted()
        var effectiveTrusted = rawTrusted

        if !rawTrusted {
            healthLock.withLock { $0.reset() }
            isSuspectedStaleSignature = false
            effectiveTrusted = false
        } else if isSuspectedStaleSignature {
            // Confirm recovery via a lightweight real AX call rather than trusting AXIsProcessTrusted() alone.
            // Only `.apiDisabled` counts as still broken.
            if performLiveAXProbe() {
                healthLock.withLock { _ = $0.recordHealthyAXCall() }
                isSuspectedStaleSignature = false
                effectiveTrusted = true
            } else {
                effectiveTrusted = false
            }
        }

        if effectiveTrusted != isTrusted {
            isTrusted = effectiveTrusted
            if effectiveTrusted {
                stopOnboardingTimer()
            }
            onStatusChanged?(effectiveTrusted)
        }
        return effectiveTrusted
    }

    public func setOnboardingMonitoringActive(_ active: Bool) {
        if active && !isTrusted {
            startOnboardingTimer()
        } else {
            stopOnboardingTimer()
        }
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func promptSystemAccessibilityDialog() {
        let options: NSDictionary = ["AXTrustedCheckOptionPrompt": true]
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func enterSuspectedStaleState() {
        isSuspectedStaleSignature = true
        if isTrusted {
            isTrusted = false
            onStatusChanged?(false)
        }
    }

    /// Performs a minimal real Accessibility API call against the system-wide element.
    /// Returns `true` for every result except `.apiDisabled` (e.g. `.success`, `.noValue`, `.cannotComplete`
    /// all prove the Accessibility bridge itself is enabled for this process).
    private func performLiveAXProbe() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedApp: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedApplicationAttribute as CFString,
            &focusedApp
        )
        return err != .apiDisabled
    }

    private func startObservingDistributedNotification() {
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedRefresh()
            }
        }
    }

    private func scheduleDebouncedRefresh() {
        debounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.refreshNow()
        }
        debounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }

    private func startOnboardingTimer() {
        guard onboardingTimer == nil else { return }
        onboardingTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
    }

    private func stopOnboardingTimer() {
        onboardingTimer?.invalidate()
        onboardingTimer = nil
    }
}
