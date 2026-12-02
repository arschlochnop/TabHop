import Foundation

public struct WindowFilterConfig: Equatable, Sendable {
    public var includeMinimized: Bool
    public var includeWindowlessApps: Bool
    public var includeHiddenApps: Bool
    public var includeOtherSpaces: Bool
    public var excludedBundleIDs: Set<String>
    public var selfPID: Int32
    public var minimumWindowSize: Double

    public init(
        includeMinimized: Bool = true,
        includeWindowlessApps: Bool = true,
        includeHiddenApps: Bool = true,
        includeOtherSpaces: Bool = true,
        excludedBundleIDs: Set<String> = [],
        selfPID: Int32 = -1,
        minimumWindowSize: Double = 60.0
    ) {
        self.includeMinimized = includeMinimized
        self.includeWindowlessApps = includeWindowlessApps
        self.includeHiddenApps = includeHiddenApps
        self.includeOtherSpaces = includeOtherSpaces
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

        if window.isAppHidden && !config.includeHiddenApps {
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

        if !window.isOnCurrentSpace && !config.includeOtherSpaces {
            return false
        }

        // Hidden-app windows may report zero bounds when queried via AX while hidden,
        // so only enforce minimumWindowSize when frame dimensions are non-zero or the app is not hidden.
        let hasValidBounds = window.frame.width >= config.minimumWindowSize
            && window.frame.height >= config.minimumWindowSize
        if !hasValidBounds {
            if window.isAppHidden && window.frame == .zero {
                return true
            }
            return false
        }

        return true
    }
}
