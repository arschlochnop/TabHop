import Foundation

public struct WindowID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt64

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public var description: String {
        "WindowID(\(rawValue))"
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

    public init(
        id: WindowID,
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
        isAppHidden: Bool = false
    ) {
        self.id = id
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
    }
}

public struct WindowItem: Equatable, Identifiable, Sendable {
    public let id: WindowID
    public let pid: Int32
    public let bundleIdentifier: String?
    public let appName: String
    public let title: String
    public let isMinimized: Bool

    public init(
        id: WindowID,
        pid: Int32,
        bundleIdentifier: String?,
        appName: String,
        title: String,
        isMinimized: Bool
    ) {
        self.id = id
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.title = title
        self.isMinimized = isMinimized
    }

    public init(metadata: WindowMetadata) {
        self.id = metadata.id
        self.pid = metadata.pid
        self.bundleIdentifier = metadata.bundleIdentifier
        self.appName = metadata.appName
        self.title = metadata.title
        self.isMinimized = metadata.isMinimized
    }

    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? appName : trimmed
    }
}
