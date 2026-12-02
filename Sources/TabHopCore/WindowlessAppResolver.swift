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
/// or Finder after closing all windows).
public enum WindowlessAppResolver {
    /// Returns trailing app entries for running regular apps that have no entry in `listedWindows`
    /// (including active windows, provisional windows, and listed minimized windows).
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

        let pidsWithWindows = Set(listedWindows.map(\.pid))
        var seenPIDs = Set<Int32>()
        var eligible: [RunningRegularApp] = []
        eligible.reserveCapacity(runningRegularApps.count)

        for app in runningRegularApps {
            guard app.pid != config.selfPID else { continue }
            guard seenPIDs.insert(app.pid).inserted else { continue }
            if let bundleID = app.bundleIdentifier, config.excludedBundleIDs.contains(bundleID) {
                continue
            }
            // Any listed window (active, minimized, or provisional) counts as having a window.
            guard !pidsWithWindows.contains(app.pid) else { continue }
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
}
