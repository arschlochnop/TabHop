import Foundation

public struct WindowID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt64

    /// High-bit sentinel reserving a disjoint ID namespace for windowless app entries,
    /// avoiding collisions with both 32-bit `CGWindowID` and fallback synthetic IDs (`>= 1 << 32`).
    public static let appEntrySentinelBit: UInt64 = 1 << 63

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static func forAppEntry(pid: Int32) -> WindowID {
        WindowID(appEntrySentinelBit | UInt64(UInt32(bitPattern: pid)))
    }

    public var isAppEntryID: Bool {
        (rawValue & Self.appEntrySentinelBit) != 0
    }

    public var description: String {
        if isAppEntryID {
            let pid = Int32(bitPattern: UInt32(truncatingIfNeeded: rawValue))
            return "AppEntry(\(pid))"
        }
        return "WindowID(\(rawValue))"
    }
}

public enum WindowSpaceLocation: Equatable, Hashable, Sendable {
    case currentDesktop
    case otherDesktop(Int)
    case fullscreen(isCurrent: Bool)

    public var isOnCurrentSpace: Bool {
        switch self {
        case .currentDesktop:
            return true
        case .otherDesktop:
            return false
        case .fullscreen(let isCurrent):
            return isCurrent
        }
    }

    public var badgeText: String? {
        switch self {
        case .currentDesktop:
            return nil
        case .otherDesktop(let index):
            return "桌面 \(index)"
        case .fullscreen:
            return "全屏"
        }
    }
}

public struct WindowRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let zero = WindowRect(x: 0, y: 0, width: 0, height: 0)

    public func matchesApproximately(_ other: WindowRect, tolerance: Double = 2.0) -> Bool {
        abs(x - other.x) <= tolerance
            && abs(y - other.y) <= tolerance
            && abs(width - other.width) <= tolerance
            && abs(height - other.height) <= tolerance
    }
}

public struct WindowMetadata: Equatable, Sendable {
    public var id: WindowID
    public var windowNumber: UInt32?
    public var pid: Int32
    public var bundleIdentifier: String?
    public var appName: String
    public var title: String
    public var role: String?
    public var subrole: String?
    public var isMinimized: Bool
    public var isFullScreen: Bool
    public var frame: WindowRect
    public var isOnCurrentSpace: Bool
    public var isAppHidden: Bool
    public var spaceLocation: WindowSpaceLocation
    /// True when the window is confirmed by WindowServer, while its AXUIElement handle
    /// is still being resolved asynchronously in the background.
    public var isProvisional: Bool

    public init(
        id: WindowID,
        windowNumber: UInt32? = nil,
        pid: Int32,
        bundleIdentifier: String?,
        appName: String,
        title: String,
        role: String? = "AXWindow",
        subrole: String? = "AXStandardWindow",
        isMinimized: Bool = false,
        isFullScreen: Bool = false,
        frame: WindowRect = WindowRect(x: 0, y: 0, width: 800, height: 600),
        isOnCurrentSpace: Bool = true,
        isAppHidden: Bool = false,
        spaceLocation: WindowSpaceLocation = .currentDesktop,
        isProvisional: Bool = false
    ) {
        self.id = id
        self.windowNumber = windowNumber
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.title = title
        self.role = role
        self.subrole = subrole
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
        self.frame = frame
        self.isOnCurrentSpace = isOnCurrentSpace
        self.isAppHidden = isAppHidden
        self.spaceLocation = spaceLocation
        self.isProvisional = isProvisional
    }
}

public struct WindowItem: Equatable, Identifiable, Sendable {
    public let id: WindowID
    public let windowNumber: UInt32?
    public let pid: Int32
    public let bundleIdentifier: String?
    public let appName: String
    public let title: String
    public let isMinimized: Bool
    public let isAppHidden: Bool
    public let spaceLocation: WindowSpaceLocation
    /// True when this item represents a running regular app with no currently listed windows
    /// (selecting it reopens/activates the app like clicking its Dock icon).
    public let isAppEntry: Bool

    public init(
        id: WindowID,
        windowNumber: UInt32? = nil,
        pid: Int32,
        bundleIdentifier: String?,
        appName: String,
        title: String,
        isMinimized: Bool,
        isAppHidden: Bool = false,
        spaceLocation: WindowSpaceLocation = .currentDesktop,
        isAppEntry: Bool = false
    ) {
        self.id = id
        self.windowNumber = windowNumber
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.title = title
        self.isMinimized = isMinimized
        self.isAppHidden = isAppHidden
        self.spaceLocation = spaceLocation
        self.isAppEntry = isAppEntry
    }

    public init(metadata: WindowMetadata) {
        self.id = metadata.id
        self.windowNumber = metadata.windowNumber
        self.pid = metadata.pid
        self.bundleIdentifier = metadata.bundleIdentifier
        self.appName = metadata.appName
        self.title = metadata.title
        self.isMinimized = metadata.isMinimized
        self.isAppHidden = metadata.isAppHidden
        self.spaceLocation = metadata.spaceLocation
        self.isAppEntry = false
    }

    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? appName : trimmed
    }

    public var spaceBadgeText: String? {
        guard !isAppEntry, !isMinimized else { return nil }
        return spaceLocation.badgeText
    }

    public var appBadgeText: String? {
        isAppEntry ? "应用" : nil
    }
}
