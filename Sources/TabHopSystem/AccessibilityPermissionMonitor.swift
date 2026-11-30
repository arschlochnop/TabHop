import AppKit
import ApplicationServices
import Foundation

/// Monitors macOS Accessibility trust state with zero idle polling.
/// Relies on `com.apple.accessibility.api` distributed notifications plus event-driven re-checks.
/// Only runs a short timer while the onboarding window is explicitly open awaiting initial grant.
@MainActor
public final class AccessibilityPermissionMonitor {
    public private(set) var isTrusted: Bool
    public var onStatusChanged: ((Bool) -> Void)?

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

    @discardableResult
    public func refreshNow() -> Bool {
        let current = AXIsProcessTrusted()
        if current != isTrusted {
            isTrusted = current
            if current {
                stopOnboardingTimer()
            }
            onStatusChanged?(current)
        }
        return current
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
