import ApplicationServices
import CoreGraphics
import Foundation

public struct ManagedSpaceInfo: Equatable, Sendable {
    public let spaceID: UInt64
    public let displayIdentifier: String
    public let desktopIndex: Int?
    public let isFullscreen: Bool
    public let isCurrentOnDisplay: Bool

    public init(
        spaceID: UInt64,
        displayIdentifier: String,
        desktopIndex: Int?,
        isFullscreen: Bool,
        isCurrentOnDisplay: Bool
    ) {
        self.spaceID = spaceID
        self.displayIdentifier = displayIdentifier
        self.desktopIndex = desktopIndex
        self.isFullscreen = isFullscreen
        self.isCurrentOnDisplay = isCurrentOnDisplay
    }
}

public enum SpaceClassification: Equatable, Sendable {
    case currentDesktop
    case otherDesktop(Int)
    case fullscreen(isCurrent: Bool)
}

public struct ManagedSpacesSnapshot: Sendable {
    public let spacesByID: [UInt64: ManagedSpaceInfo]
    public let allSpaceIDs: [UInt64]
    public let activeSpaceIDs: Set<UInt64>

    public init(
        spacesByID: [UInt64: ManagedSpaceInfo],
        allSpaceIDs: [UInt64],
        activeSpaceIDs: Set<UInt64>
    ) {
        self.spacesByID = spacesByID
        self.allSpaceIDs = allSpaceIDs
        self.activeSpaceIDs = activeSpaceIDs
    }

    public func classify(spaceIDs: [UInt64]) -> SpaceClassification {
        let matched = spaceIDs.compactMap { spacesByID[$0] }
        guard !matched.isEmpty else {
            return .currentDesktop
        }

        // If the window belongs to any currently active fullscreen space, mark as active fullscreen.
        if let activeFS = matched.first(where: { $0.isFullscreen && $0.isCurrentOnDisplay }) {
            _ = activeFS
            return .fullscreen(isCurrent: true)
        }

        // If it belongs to any currently active normal desktop space, treat as current desktop.
        if matched.contains(where: { !$0.isFullscreen && $0.isCurrentOnDisplay }) {
            return .currentDesktop
        }

        // Otherwise check non-active fullscreen space first, then other desktop index.
        if matched.contains(where: { $0.isFullscreen }) {
            return .fullscreen(isCurrent: false)
        }

        if let desktopIndex = matched.compactMap(\.desktopIndex).first {
            return .otherDesktop(desktopIndex)
        }

        return .currentDesktop
    }
}

public struct WindowServerWindowRow: Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let level: Int32
    public let parentWindowID: CGWindowID
    public let tags: UInt64
    public let attributes: UInt64
    public let spaceIDs: [UInt64]
    public let zIndex: Int

    public init(
        windowID: CGWindowID,
        pid: pid_t,
        level: Int32,
        parentWindowID: CGWindowID,
        tags: UInt64,
        attributes: UInt64,
        spaceIDs: [UInt64],
        zIndex: Int
    ) {
        self.windowID = windowID
        self.pid = pid
        self.level = level
        self.parentWindowID = parentWindowID
        self.tags = tags
        self.attributes = attributes
        self.spaceIDs = spaceIDs
        self.zIndex = zIndex
    }

    /// Standard document/app window bit (bit 0 in SkyLight tags; excludes fullscreen backdrop/titlebar chrome; verified live on macOS 26.7.1).
    public var isDocumentSurface: Bool {
        (tags & 0x1) != 0
    }

    /// Ordered-in on its Space (bit 1 of attributes = 0x2; verified live on macOS 26.7.1 across current desktop,
    /// other desktops, and native fullscreen spaces).
    public var isOrderedIn: Bool {
        (attributes & 0x2) != 0
    }

    /// Minimized window bit (bit 60 in SkyLight window tags; verified live on macOS 26.7.1:
    /// e.g. 0x1300000100480001 on both current and other-desktop minimized windows).
    public var isMinimizedTag: Bool {
        (tags & (1 << 60)) != 0
    }

    /// Hidden application bit (bit 39 in SkyLight window tags; verified live on macOS 26.7.1:
    /// e.g. 0x0000008100480001 on Cmd+H hidden apps across spaces).
    public var isHiddenAppTag: Bool {
        (tags & (1 << 39)) != 0
    }

    /// Managed document surface bits (bits 56-57 = 0x0300000000000000; verified live on macOS 26.7.1).
    /// Note: These bits remain set even on Cmd+W ordered-out windows (e.g. Music `tags=0x0300000100480001 attr=0x1`),
    /// so candidate filtering does NOT rely on them to accept ordered-out surfaces.
    public var hasManagedDocumentTag: Bool {
        (tags & 0x300000000000000) != 0
    }
}

/// Exact reason why `resolveMissingAXElements` stopped scanning `[startElementID, startElementID + span)`.
public enum RemoteTokenScanStopReason: Equatable, Sendable {
    case foundAll
    case spanCompleted
    case timeBudgetReached
    case appUnresponsive
    case apiDisabled
}

public struct RemoteTokenScanResult: @unchecked Sendable {
    public let found: [CGWindowID: AXUIElement]
    public let nextElementID: UInt64
    public let stopReason: RemoteTokenScanStopReason

    public var appUnresponsive: Bool {
        stopReason == .appUnresponsive
    }

    public var apiDisabled: Bool {
        stopReason == .apiDisabled
    }

    public init(
        found: [CGWindowID: AXUIElement],
        nextElementID: UInt64,
        stopReason: RemoteTokenScanStopReason = .spanCompleted
    ) {
        self.found = found
        self.nextElementID = nextElementID
        self.stopReason = stopReason
    }
}

/// Protocol isolating all private macOS WindowServer / HIServices calls behind a clean boundary.
/// Every method is failable so the rest of TabHop can degrade cleanly to public APIs without crashing.
public protocol WindowServerBridge: Sendable {
    /// True if all required private symbols were resolved dynamically at startup.
    var hasRequiredSymbols: Bool { get }
    /// True when full mode is currently healthy (symbols loaded and not in consecutive-failure degradation).
    var isFullModeAvailable: Bool { get }
    func managedSpaces() -> ManagedSpacesSnapshot?
    func allSpaceWindowRows(spaces: ManagedSpacesSnapshot) -> [WindowServerWindowRow]?
    func windowRow(for windowID: CGWindowID) -> WindowServerWindowRow?
    func spaces(for windowID: CGWindowID) -> [UInt64]?
    func windowID(for element: AXUIElement) -> CGWindowID?
    func resolveMissingAXElements(
        pid: pid_t,
        missingWindowIDs: Set<CGWindowID>,
        startElementID: UInt64,
        timeBudgetSeconds: TimeInterval
    ) -> RemoteTokenScanResult
    func focusWindow(pid: pid_t, windowID: CGWindowID, axElement: AXUIElement?) -> Bool
}

public final class PublicFallbackWindowServerBridge: WindowServerBridge {
    public init() {}

    public var hasRequiredSymbols: Bool { false }
    public var isFullModeAvailable: Bool { false }

    public func managedSpaces() -> ManagedSpacesSnapshot? { nil }

    public func allSpaceWindowRows(spaces: ManagedSpacesSnapshot) -> [WindowServerWindowRow]? { nil }

    public func windowRow(for windowID: CGWindowID) -> WindowServerWindowRow? { nil }

    public func spaces(for windowID: CGWindowID) -> [UInt64]? { nil }

    public func windowID(for element: AXUIElement) -> CGWindowID? { nil }

    public func resolveMissingAXElements(
        pid: pid_t,
        missingWindowIDs: Set<CGWindowID>,
        startElementID: UInt64,
        timeBudgetSeconds: TimeInterval
    ) -> RemoteTokenScanResult {
        RemoteTokenScanResult(found: [:], nextElementID: startElementID)
    }

    public func focusWindow(pid: pid_t, windowID: CGWindowID, axElement: AXUIElement?) -> Bool {
        false
    }
}
