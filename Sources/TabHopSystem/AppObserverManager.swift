import AppKit
import ApplicationServices
import Foundation
import TabHopCore

fileprivate final class AXObserverContext {
    let pid: pid_t
    weak var manager: AppObserverManager?

    init(pid: pid_t, manager: AppObserverManager) {
        self.pid = pid
        self.manager = manager
    }
}

/// Manages Layer 1 (app-level) and Layer 2 (per-window) `AXObserver` subscriptions,
/// exponential backoff retries on transient launch failures, and the dedicated RunLoop thread.
/// All mutating methods must be called on `workQueue`.
final class AppObserverManager: @unchecked Sendable {
    private final class AppObserverEntry {
        let observer: AXObserver
        let context: AXObserverContext
        var isAppSubscribed: Bool = false
        var subscribedWindowElements: [WindowID: AXUIElement] = [:]

        init(observer: AXObserver, context: AXObserverContext) {
            self.observer = observer
            self.context = context
        }
    }

    private struct RetryState {
        var attempts: Int = 0
        var workItem: DispatchWorkItem?
    }

    private static let appNotifications: [String] = [
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXApplicationActivatedNotification,
    ]

    private static let perWindowNotifications: [String] = [
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXTitleChangedNotification,
    ]

    private static let retryBackoffDelays: [TimeInterval] = [0.2, 0.5, 1.0, 2.0, 4.0]

    private let workQueue: DispatchQueue
    private let observerThread = AXObserverRunLoopThread()
    private var appObservers: [pid_t: AppObserverEntry] = [:]
    private var observerRetries: [pid_t: RetryState] = [:]
    private var isActive = false

    var onAXEvent: ((pid_t, AXUIElement, String) -> Void)?
    var onAPIDisabled: ((pid_t) -> Void)?
    var onAXHealthy: (() -> Void)?

    init(workQueue: DispatchQueue) {
        self.workQueue = workQueue
    }

    func start() {
        isActive = true
        observerThread.start()
    }

    func stopSync() {
        isActive = false
        for (_, retry) in observerRetries {
            retry.workItem?.cancel()
        }
        observerRetries.removeAll()
        removeAllAppObservers()
        observerThread.stop()
    }

    func attachObserverIfNeeded(pid: pid_t) {
        guard isActive else { return }
        if let existing = appObservers[pid], existing.isAppSubscribed {
            return
        }

        let entry: AppObserverEntry
        if let existing = appObservers[pid] {
            entry = existing
        } else {
            var observerRef: AXObserver?
            let createErr = AXObserverCreate(pid, appObserverCallback, &observerRef)
            if createErr == .apiDisabled {
                onAPIDisabled?(pid)
                return
            }
            guard createErr == .success, let observer = observerRef else {
                scheduleObserverRetry(pid: pid)
                return
            }

            let context = AXObserverContext(pid: pid, manager: self)
            entry = AppObserverEntry(observer: observer, context: context)
            appObservers[pid] = entry

            let source = AXObserverGetRunLoopSource(observer)
            nonisolated(unsafe) let unsafeSource = source
            observerThread.perform {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), unsafeSource, .defaultMode)
            }
        }

        let refcon = Unmanaged.passUnretained(entry.context).toOpaque()
        let appElement = AXUIElementCreateApplication(pid)
        AXUtilities.setTimeout(appElement)

        var anyCoreSucceeded = false
        var sawTransientFailure = false
        var sawAPIDisabled = false

        for notification in Self.appNotifications {
            let err = AXObserverAddNotification(entry.observer, appElement, notification as CFString, refcon)
            switch err {
            case .success, .notificationAlreadyRegistered:
                if notification == kAXFocusedWindowChangedNotification || notification == kAXWindowCreatedNotification {
                    anyCoreSucceeded = true
                }
            case .apiDisabled:
                sawAPIDisabled = true
            case .cannotComplete, .invalidUIElement, .failure:
                sawTransientFailure = true
            default:
                break
            }
        }

        if sawAPIDisabled {
            onAPIDisabled?(pid)
            return
        }

        if anyCoreSucceeded && !sawTransientFailure {
            entry.isAppSubscribed = true
            cancelObserverRetry(pid: pid)
            onAXHealthy?()
        } else {
            // Do NOT mark as subscribed when initial registration fails; retry with backoff.
            entry.isAppSubscribed = false
            scheduleObserverRetry(pid: pid)
        }
    }

    func cancelObserverRetry(pid: pid_t) {
        if let state = observerRetries.removeValue(forKey: pid) {
            state.workItem?.cancel()
        }
    }

    func subscribeWindowNotifications(pid: pid_t, windowID: WindowID, element: AXUIElement) {
        guard let entry = appObservers[pid] else { return }
        if let existing = entry.subscribedWindowElements[windowID], CFEqual(existing, element) {
            return
        }

        let refcon = Unmanaged.passUnretained(entry.context).toOpaque()
        var registeredAny = false
        for notification in Self.perWindowNotifications {
            let err = AXObserverAddNotification(entry.observer, element, notification as CFString, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                registeredAny = true
            }
        }
        if registeredAny {
            entry.subscribedWindowElements[windowID] = element
        }
    }

    func unsubscribeWindowNotifications(pid: pid_t, windowID: WindowID, element: AXUIElement?) {
        guard let entry = appObservers[pid] else { return }
        let target = entry.subscribedWindowElements.removeValue(forKey: windowID) ?? element
        guard let target else { return }
        for notification in Self.perWindowNotifications {
            _ = AXObserverRemoveNotification(entry.observer, target, notification as CFString)
        }
    }

    func removeAppObserver(pid: pid_t) {
        cancelObserverRetry(pid: pid)
        guard let entry = appObservers.removeValue(forKey: pid) else { return }
        let source = AXObserverGetRunLoopSource(entry.observer)
        nonisolated(unsafe) let unsafeSource = source
        observerThread.performSync {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), unsafeSource, .defaultMode)
        }
    }

    private func removeAllAppObservers() {
        let entries = Array(appObservers.values)
        appObservers.removeAll()
        guard !entries.isEmpty else { return }

        let sources = entries.map { AXObserverGetRunLoopSource($0.observer) }
        nonisolated(unsafe) let unsafeSources = sources
        observerThread.performSync {
            let rl = CFRunLoopGetCurrent()
            for source in unsafeSources {
                CFRunLoopRemoveSource(rl, source, .defaultMode)
            }
        }
    }

    private func scheduleObserverRetry(pid: pid_t) {
        guard isActive else { return }
        var state = observerRetries[pid] ?? RetryState()
        guard state.attempts < Self.retryBackoffDelays.count else { return }
        if state.workItem != nil { return }

        let delay = Self.retryBackoffDelays[state.attempts]
        state.attempts += 1

        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isActive else { return }
            self.observerRetries[pid]?.workItem = nil
            guard NSRunningApplication(processIdentifier: pid) != nil else {
                self.observerRetries.removeValue(forKey: pid)
                return
            }
            self.attachObserverIfNeeded(pid: pid)
        }
        state.workItem = item
        observerRetries[pid] = state
        workQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    fileprivate func enqueueAXEvent(pid: pid_t, element: AXUIElement, notification: String) {
        nonisolated(unsafe) let unsafeElement = element
        workQueue.async { [weak self] in
            guard let self, self.isActive else { return }
            self.onAXEvent?(pid, unsafeElement, notification)
        }
    }
}

private func appObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let context = Unmanaged<AXObserverContext>.fromOpaque(refcon).takeUnretainedValue()
    context.manager?.enqueueAXEvent(
        pid: context.pid,
        element: element,
        notification: notification as String
    )
}
