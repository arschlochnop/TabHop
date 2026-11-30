import Foundation

public struct WindowFilterConfig: Equatable, Sendable {
    public var includeMinimized: Bool
    public var excludedBundleIDs: Set<String>
    public var selfPID: Int32
    public var minimumWindowSize: Double

    public init(
        includeMinimized: Bool = true,
        excludedBundleIDs: Set<String> = [],
        selfPID: Int32 = -1,
        minimumWindowSize: Double = 60.0
    ) {
        self.includeMinimized = includeMinimized
        self.excludedBundleIDs = excludedBundleIDs
        self.selfPID = selfPID
        self.minimumWindowSize = minimumWindowSize
    }
}

public enum WindowFilter {
    public static let allowedSubroles: Set<String> = [
        "AXStandardWindow",
        "AXDialog",
    ]

    public static func shouldInclude(_ window: WindowMetadata, config: WindowFilterConfig) -> Bool {
        if window.pid == config.selfPID {
            return false
        }

        if let bundleID = window.bundleIdentifier, config.excludedBundleIDs.contains(bundleID) {
            return false
        }

        if window.isAppHidden || window.isFullScreen {
            return false
        }

        guard window.role == "AXWindow" else {
            return false
        }

        if let subrole = window.subrole, !subrole.isEmpty {
            guard allowedSubroles.contains(subrole) else {
                return false
            }
        } else {
            let trimmedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTitle.isEmpty {
                return false
            }
        }

        if window.isMinimized {
            return config.includeMinimized
        }

        guard window.isOnCurrentSpace else {
            return false
        }

        if window.frame.width < config.minimumWindowSize || window.frame.height < config.minimumWindowSize {
            return false
        }

        return true
    }
}
