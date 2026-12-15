import Foundation

/// Value representation of a running regular (Dock-visible) application used by `WindowlessAppResolver`.
public struct RunningRegularApp: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let bundleIdentifier: String?
    public let appName: String
    public let isHidden: Bool
    /// Timestamp of the most recent time this app was in the foreground (`nil` if not yet observed active).
    public let lastActivatedAt: TimeInterval?

    public init(
        pid: Int32,
        bundleIdentifier: String?,
        appName: String,
        isHidden: Bool = false,
        lastActivatedAt: TimeInterval? = nil
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.isHidden = isHidden
        self.lastActivatedAt = lastActivatedAt
    }
}

/// Pure function deciding which running regular applications should appear as trailing "app entries"
/// when they currently have no listed window entries (e.g. WeChat after clicking the close button,
/// or Finder after closing all windows), or when a primary-window-centric app (e.g. WeChat) only
/// has auxiliary/mini-program windows open while its main window is closed.
public enum WindowlessAppResolver {
    private static let weChatBundleIDPrefix = "com.tencent.xinwechat"
    private static let weChatMainWindowTitles: Set<String> = ["微信", "wechat", "weixin"]

    /// Returns trailing app entries for running regular apps that have no entry in `listedWindows`
    /// (including active windows, provisional windows, and listed minimized windows), or for apps
    /// like WeChat whose main window is closed while only mini-program / auxiliary windows remain.
    ///
    /// Ordering:
    /// - Sorted by `lastActivatedAt` descending (most recently frontmost first).
    /// - Apps with a recorded `lastActivatedAt` precede apps with `nil`.
    /// - Tie-broken deterministically by `appName` (case-insensitive ascending), then `pid` ascending.
    public static func appEntries(
        runningRegularApps: [RunningRegularApp],
        listedWindows: [WindowItem],
        config: WindowFilterConfig
    ) -> [WindowItem] {
        guard config.includeWindowlessApps else { return [] }

        let windowsByPID = Dictionary(grouping: listedWindows, by: \.pid)
        var seenPIDs = Set<Int32>()
        var eligible: [RunningRegularApp] = []
        eligible.reserveCapacity(runningRegularApps.count)

        for app in runningRegularApps {
            guard app.pid != config.selfPID else { continue }
            guard seenPIDs.insert(app.pid).inserted else { continue }
            if let bundleID = app.bundleIdentifier, config.excludedBundleIDs.contains(bundleID) {
                continue
            }
            if let pidWindows = windowsByPID[app.pid], !pidWindows.isEmpty {
                // Most apps are satisfied by any listed window (active, minimized, or provisional).
                // For primary-window-centric apps like WeChat, auxiliary/mini-program windows share
                // the same PID; if the main window itself is closed, keep an app entry so the user
                // can reopen the main chat window from the switcher.
                if !requiresMainWindowPresence(for: app) || hasPrimaryWindow(for: app, in: pidWindows) {
                    continue
                }
            }
            eligible.append(app)
        }

        eligible.sort { lhs, rhs in
            switch (lhs.lastActivatedAt, rhs.lastActivatedAt) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                let nameOrder = lhs.appName.localizedCaseInsensitiveCompare(rhs.appName)
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }
                return lhs.pid < rhs.pid
            }
        }

        return eligible.map { app in
            WindowItem(
                id: .forAppEntry(pid: app.pid),
                windowNumber: nil,
                pid: app.pid,
                bundleIdentifier: app.bundleIdentifier,
                appName: app.appName,
                title: "",
                isMinimized: false,
                isAppHidden: app.isHidden,
                spaceLocation: .currentDesktop,
                isAppEntry: true
            )
        }
    }

    private static func requiresMainWindowPresence(for app: RunningRegularApp) -> Bool {
        guard let bundleID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !bundleID.isEmpty
        else { return false }
        return bundleID == weChatBundleIDPrefix || bundleID.hasPrefix(weChatBundleIDPrefix + ".")
    }

    private static func hasPrimaryWindow(for app: RunningRegularApp, in windows: [WindowItem]) -> Bool {
        let normalizedAppName = app.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return windows.contains { item in
            let normalizedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // Provisional or untitled windows count as present to avoid flickering a duplicate app entry.
            if normalizedTitle.isEmpty {
                return true
            }
            if !normalizedAppName.isEmpty && normalizedTitle == normalizedAppName {
                return true
            }
            return weChatMainWindowTitles.contains(normalizedTitle)
        }
    }
}
